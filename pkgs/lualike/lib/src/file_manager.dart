import 'dart:convert';

import 'package:lualike/lualike.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/utils/file_system_utils.dart' as fs;
import 'package:lualike/src/utils/platform_utils.dart' as platform;
import 'package:path/path.dart' as path;

/// Manages source file loading and virtual file system for the VM.
///
/// Provides functionality to load source files from both the physical file system
/// and a virtual in-memory file system. Supports configurable search paths and
/// module resolution for the import system.
class FileManager {
  /// Map of virtual files by path.
  final Map<String, String> _virtualFiles = {};

  /// Returns the registered contents of an exact virtual path synchronously.
  String? virtualFile(String filename) =>
      _virtualFiles[path.normalize(filename)];

  /// Base search paths for finding modules.
  final List<String> _searchPaths = ['.'];

  /// Reference to the runtime (may be null)
  LuaRuntime? _interpreter;
  final LuaRuntimeBackend? _filesystemOwner;
  LuaRuntimeBackend? get _filesystemRuntime => _filesystemOwner ?? _interpreter;

  /// Tracks resolved globs and their absolute paths for debugging
  final List<Map<String, String>> _resolvedGlobs = [];

  /// Get the list of resolved globs for debugging
  List<Map<String, String>> get resolvedGlobs => _resolvedGlobs;

  /// Returns the current list of module search paths.
  List<String> get searchPaths => _searchPaths;

  /// Creates a new FileManager instance.
  ///
  /// [interpreter] - Optional reference to the runtime for accessing script paths
  /// [filesystemRuntime] selects a scoped filesystem for external runtimes.
  FileManager({LuaRuntime? interpreter, LuaRuntimeBackend? filesystemRuntime})
    : _interpreter = interpreter,
      _filesystemOwner = filesystemRuntime {
    // Initialize with current directory as default search path.
    _searchPaths.add('.');
    try {
      final currentDir = _getCurrentDirectory();
      if (currentDir != null && !_searchPaths.contains(currentDir)) {
        _searchPaths.add(currentDir);
        Logger.debugLazy(
          () => "Added current working directory to search paths: $currentDir",
          category: 'FileManager',
        );
      }
    } catch (e) {
      Logger.debugLazy(
        () => "Could not add current working directory to search paths: $e",
        category: 'FileManager',
      );
    }
    // Add the Dart script directory to search paths - only if not in product mode
    if (!isProductMode) {
      try {
        // Try to get the script path
        String? dartScriptPath;
        try {
          dartScriptPath = platform.scriptPath;
        } catch (e) {
          Logger.debugLazy(
            () => "Platform.script not available: $e",
            category: 'FileManager',
          );
        }

        if (dartScriptPath != null && dartScriptPath.isNotEmpty) {
          final dartScriptDir = path.dirname(dartScriptPath);
          if (!_searchPaths.contains(dartScriptDir)) {
            _searchPaths.add(dartScriptDir);
            Logger.debugLazy(
              () =>
                  "Added Dart script directory to search paths: $dartScriptDir",
              category: 'FileManager',
            );
          }

          // Also try to add the project root directory
          try {
            final projectRoot = path.dirname(path.dirname(dartScriptPath));
            if (!_searchPaths.contains(projectRoot)) {
              _searchPaths.add(projectRoot);
              Logger.debugLazy(
                () => "Added project root to search paths: $projectRoot",
                category: 'FileManager',
              );
            }
          } catch (e) {
            Logger.debugLazy(
              () => "Could not add project root to search paths: $e",
              category: 'FileManager',
            );
          }
        }
      } catch (e) {
        Logger.debugLazy(
          () => "Could not add Dart script directory to search paths: $e",
          category: 'FileManager',
        );
      }
    } else {
      Logger.debugLazy(
        () =>
            "Running as compiled executable, skipping Platform.script path resolution",
        category: 'FileManager',
      );
    }

    // If interpreter is provided, try to get the script path immediately
    if (_interpreter?.currentScriptPath != null) {
      final scriptDir = path.dirname(_interpreter!.currentScriptPath!);
      if (!_searchPaths.contains(scriptDir)) {
        _searchPaths.add(scriptDir);
        Logger.debugLazy(
          () => "Added script directory to search paths: $scriptDir",
          category: 'FileManager',
        );
      }
    }
  }

  /// Clears the list of resolved globs
  void clearResolvedGlobs() {
    _resolvedGlobs.clear();
  }

  /// Adds a resolved glob to the tracking list
  void _addResolvedGlob(String pattern, String resolvedPath) {
    _resolvedGlobs.add({'pattern': pattern, 'resolved': resolvedPath});
  }

  /// Sets the interpreter reference.
  ///
  /// This allows the file manager to access the current script path.
  void setInterpreter(LuaRuntime interpreter) {
    _interpreter = interpreter;

    // When interpreter is set, add the current script path to search paths if available
    if (_interpreter?.currentScriptPath != null) {
      final scriptDir = path.dirname(_interpreter!.currentScriptPath!);
      if (!_searchPaths.contains(scriptDir)) {
        _searchPaths.add(scriptDir);
        Logger.debugLazy(
          () => "Added script directory to search paths: $scriptDir",
          category: 'FileManager',
        );
      }
    }
  }

  // In lualike/lib/src/file_manager.dart

  /// Registers a virtual file that will be available to load().
  ///
  /// [virtualPath] - The path where the virtual file will be accessible
  /// [content] - The content of the virtual file
  void registerVirtualFile(String virtualPath, String content) {
    // Normalize the path before storing
    final normalizedPath = path.normalize(virtualPath);
    _virtualFiles[normalizedPath] = content;

    // Also register without extension if it has one
    if (path.extension(normalizedPath).isNotEmpty) {
      final baseName = normalizedPath.substring(
        0,
        normalizedPath.lastIndexOf('.'),
      );
      if (!_virtualFiles.containsKey(baseName)) {
        _virtualFiles[baseName] = content;
      }
    }

    Logger.debugLazy(
      () => "Registered virtual file: $normalizedPath",
      category: 'FileManager',
    );
  }

  /// Returns the normalized script path and directory exposed to Lua.
  static ({String path, String directory}) scriptPaths(String scriptPath) {
    final directory = path.dirname(scriptPath);
    String normalize(String value) =>
        path.url.joinAll(path.split(path.normalize(value)));
    return (path: normalize(scriptPath), directory: normalize(directory));
  }

  /// Adds a directory to the module search path.
  ///
  /// [searchPath] - The directory path to add to the search paths
  void addSearchPath(String searchPath) {
    final normalized = path.normalize(searchPath);
    if (!_searchPaths.contains(normalized)) {
      _searchPaths.add(normalized);
    }
  }

  /// Loads source code from a file or virtual file.
  ///
  /// Attempts to load the file from both virtual and physical file systems,
  /// trying different extensions and search paths.
  ///
  /// [filePath] - The path of the file to load
  /// [preserveRawBytes] - If true, read as raw bytes to preserve high byte values
  /// Returns the file contents if found, null otherwise
  Future<String?> loadSource(
    String filePath, {
    bool preserveRawBytes = false,
  }) async {
    String virtualSource(String name) {
      final source = _virtualFiles[name]!;
      return preserveRawBytes ? latin1.decode(utf8.encode(source)) : source;
    }

    final extensions = ['', '.lua'];
    final normalizedFilePath = path.normalize(filePath);

    // Fast path: if the given path exists as-is (absolute or relative), read it directly
    try {
      if (await _fileExists(normalizedFilePath)) {
        return await _readFileWithStrategy(
          normalizedFilePath,
          preserveRawBytes,
        );
      }
    } catch (_) {
      // Ignore and fall back to search paths
    }

    // Check if we have a current script path and add its directory to search paths
    if (_interpreter?.currentScriptPath != null) {
      final scriptDir = path.dirname(_interpreter!.currentScriptPath!);
      if (!_searchPaths.contains(scriptDir)) {
        _searchPaths.add(scriptDir);
        Logger.debugLazy(
          () => "Added script directory to search paths: $scriptDir",
          category: 'FileManager',
        );
      }
    }

    // Add current working directory to search paths
    try {
      final currentDir = _getCurrentDirectory();
      if (currentDir != null && !_searchPaths.contains(currentDir)) {
        _searchPaths.add(currentDir);
        Logger.debugLazy(
          () => "Added current working directory to search paths: $currentDir",
          category: 'FileManager',
        );
      }
    } catch (e) {
      Logger.debugLazy(
        () => "Could not add current working directory to search paths: $e",
        category: 'FileManager',
      );
    }

    // Add Dart script directory to search paths if available and not in product mode
    if (!isProductMode) {
      try {
        final dartScriptPath = platform.scriptPath;
        if (dartScriptPath == null) {
          throw Exception("Dart script path is null");
        }
        final dartScriptDir = path.dirname(dartScriptPath);
        if (!_searchPaths.contains(dartScriptDir)) {
          _searchPaths.add(dartScriptDir);
          Logger.debugLazy(
            () => "Added Dart script directory to search paths: $dartScriptDir",
            category: 'FileManager',
          );
        }

        // Also add project root to search paths
        final projectRoot = path.dirname(path.dirname(dartScriptPath));
        if (!_searchPaths.contains(projectRoot)) {
          _searchPaths.add(projectRoot);
          Logger.debugLazy(
            () => "Added project root to search paths: $projectRoot",
            category: 'FileManager',
          );
        }

        // Add special directories to search paths
        final specialDirs = [
          path.join(projectRoot, 'test'),
          path.join(projectRoot, '.lua-tests'),
        ];

        for (final dir in specialDirs) {
          if (!_searchPaths.contains(dir) && (await _directoryExists(dir))) {
            _searchPaths.add(dir);
            Logger.debugLazy(
              () => "Added special directory to search paths: $dir",
              category: 'FileManager',
            );
          }
        }
      } catch (e) {
        Logger.debugLazy(
          () => "Could not add Dart script directory to search paths: $e",
          category: 'FileManager',
        );
      }
    } else {
      Logger.debugLazy(
        () =>
            "Running as compiled executable, skipping Platform.script path resolution in loadSource",
        category: 'FileManager',
      );
    }

    // Try exact name first
    for (final ext in extensions) {
      final name = path.normalize(normalizedFilePath + ext);
      // Check virtual files
      if (_virtualFiles.containsKey(name)) {
        return virtualSource(name);
      }
    }

    // Try with search paths
    for (final searchPath in _searchPaths) {
      for (final ext in extensions) {
        final fullPath = path.normalize(
          path.join(searchPath, normalizedFilePath + ext),
        );

        // Check virtual files again with full path
        if (_virtualFiles.containsKey(fullPath)) {
          return virtualSource(fullPath);
        }

        // Try physical file
        final file = await _fileExists(fullPath);
        if (file) {
          return await _readFileWithStrategy(fullPath, preserveRawBytes);
        }
      }
    }

    // If the path is relative, try resolving it relative to the current working directory
    if (!path.isAbsolute(normalizedFilePath)) {
      try {
        final currentDir = _getCurrentDirectory();
        if (currentDir == null) {
          throw Exception("Current directory is null");
        }

        for (final ext in extensions) {
          final fullPath = path.normalize(
            path.join(currentDir, normalizedFilePath + ext),
          );

          // Check virtual files with this path
          if (_virtualFiles.containsKey(fullPath)) {
            return virtualSource(fullPath);
          }

          // Try physical file
          final file = await _fileExists(fullPath);
          if (file) {
            return await _readFileWithStrategy(fullPath, preserveRawBytes);
          }
        }
      } catch (e) {
        Logger.debugLazy(
          () => "Error resolving path relative to current directory: $e",
          category: 'FileManager',
        );
      }
    }

    // If the path is relative, try resolving it relative to the Dart script path
    if (!path.isAbsolute(normalizedFilePath)) {
      try {
        final dartScriptPath = platform.scriptPath;
        if (dartScriptPath == null) {
          throw Exception("Dart script path is null");
        }
        final dartScriptDir = path.dirname(dartScriptPath);

        for (final ext in extensions) {
          final fullPath = path.normalize(
            path.join(dartScriptDir, normalizedFilePath + ext),
          );

          // Check virtual files with this path
          if (_virtualFiles.containsKey(fullPath)) {
            return virtualSource(fullPath);
          }

          // Try physical file
          final file = await _fileExists(fullPath);
          if (file) {
            return await _readFileWithStrategy(fullPath, preserveRawBytes);
          }
        }

        // Try project root
        final projectRoot = path.dirname(path.dirname(dartScriptPath));
        for (final ext in extensions) {
          final fullPath = path.normalize(
            path.join(projectRoot, normalizedFilePath + ext),
          );

          // Check virtual files with this path
          if (_virtualFiles.containsKey(fullPath)) {
            return virtualSource(fullPath);
          }

          // Try physical file
          final file = await _fileExists(fullPath);
          if (file) {
            return await _readFileWithStrategy(fullPath, preserveRawBytes);
          }
        }
      } catch (e) {
        Logger.debugLazy(
          () => "Error resolving path relative to Dart script path: $e",
          category: 'FileManager',
        );
      }
    }

    return null;
  }

  /// Reads a file using the appropriate strategy based on the preserveRawBytes flag
  Future<String?> _readFileWithStrategy(
    String file,
    bool preserveRawBytes,
  ) async {
    final bytes = await _readFileAsBytes(file);
    if (bytes == null) {
      return null;
    }

    if (preserveRawBytes) {
      // Preserve byte identity for legacy Lua source/binary payloads.
      return latin1.decode(bytes);
    }

    try {
      return utf8.decode(bytes);
    } on FormatException {
      // Upstream suite files such as strings.lua still use ISO Latin bytes.
      return latin1.decode(bytes);
    }
  }

  /// Clears all registered virtual files.
  void clearVirtualFiles() {
    _virtualFiles.clear();
  }

  /// Sets the module search paths.
  ///
  /// [paths] - The new list of paths to search for modules
  void setSearchPaths(List<String> paths) {
    _searchPaths
      ..clear()
      ..addAll(paths.map((p) => path.normalize(p)));
  }

  /// Gets the full path for a module name.
  ///
  /// Resolves a module name to its full path by checking virtual files and
  /// physical files in all search paths, with support for dot notation.
  ///
  /// [moduleName] - The name of the module to resolve
  /// Returns the resolved path if found, null otherwise
  Future<String?> resolveModulePath(String moduleName) async {
    final extensions = ['', '.lua'];
    final normalizedModuleName = path.normalize(moduleName);

    // Clear previous resolved globs for this resolution
    clearResolvedGlobs();

    Logger.debugLazy(() => "DEBUG: Resolving module path for: $moduleName");
    Logger.debugLazy(() => "DEBUG: Current search paths: $_searchPaths");

    // Try exact module name first
    for (final ext in extensions) {
      final name = path.normalize(normalizedModuleName + ext);
      if (_virtualFiles.containsKey(name)) {
        Logger.debugLazy(
          () => "Module '$moduleName' found in virtual files as '$name'",
          category: 'FileManager',
        );
        return name;
      }
    }

    Logger.debugLazy(() => 'Module name: $moduleName', category: 'FileManager');
    Logger.debugLazy(
      () =>
          'Module name with dots: ${moduleName.replaceAll('.', path.separator)}',
      category: 'FileManager',
    );
    Logger.debugLazy(
      () => "Search paths: $_searchPaths",
      category: 'FileManager',
    );

    // Get package.path if available
    String packagePath = '';
    try {
      // Get package.path from the environment
      final packagePathValue = _getPackagePath();
      if (packagePathValue != null) {
        packagePath = packagePathValue;
        Logger.debugLazy(
          () => "Using package.path: $packagePath",
          category: 'FileManager',
        );
      }
    } catch (e) {
      Logger.debugLazy(
        () => "Error getting package.path: $e",
        category: 'FileManager',
      );
      // Don't rethrow the exception, just continue with default paths
      // This allows the require function to handle the error
    }

    // Parse package.path into templates
    final List<String> templates = [];
    if (packagePath.isNotEmpty) {
      templates.addAll(packagePath.split(';'));
    }

    // Add default templates if package.path is empty
    if (templates.isEmpty) {
      templates.add('./?.lua');
      templates.add('./?/init.lua');
    }

    // Add current working directory templates
    try {
      final currentDir = _getCurrentDirectory();
      if (currentDir == null) {
        throw Exception("Current directory is null");
      }
      Logger.debugLazy(
        () => "Using current working directory: $currentDir",
        category: 'FileManager',
      );

      // Add current directory templates at the beginning to prioritize them
      if (!templates.contains('$currentDir/?.lua')) {
        templates.insert(0, '$currentDir/?/init.lua');
        templates.insert(0, '$currentDir/?.lua');
        Logger.debugLazy(
          () => "Added current directory templates to beginning of search path",
          category: 'FileManager',
        );
      }

      // Also add project root templates if not in product mode
      if (!isProductMode) {
        try {
          final projectRoot = path.dirname(
            path.dirname(platform.scriptPath ?? ''),
          );
          if (projectRoot != currentDir &&
              !templates.contains('$projectRoot/?.lua')) {
            templates.insert(0, '$projectRoot/?/init.lua');
            templates.insert(0, '$projectRoot/?.lua');
            Logger.debugLazy(
              () => "Added project root templates to beginning of search path",
              category: 'FileManager',
            );
          }
        } catch (e) {
          Logger.debugLazy(
            () => "Error getting project root: $e",
            category: 'FileManager',
          );
        }
      }
    } catch (e) {
      Logger.debugLazy(
        () => "Error getting current working directory: $e",
        category: 'FileManager',
      );
    }

    // Get the current script directory if available
    String? scriptDir;
    if (_interpreter?.currentScriptPath != null) {
      scriptDir = path.dirname(_interpreter!.currentScriptPath!);
      Logger.debugLazy(
        () => "Using script directory: $scriptDir",
        category: 'FileManager',
      );

      // Add script directory templates at the beginning to prioritize them
      if (!templates.contains('$scriptDir/?.lua')) {
        templates.insert(0, '$scriptDir/?/init.lua');
        templates.insert(0, '$scriptDir/?.lua');
        Logger.debugLazy(
          () => "Added script directory templates to beginning of search path",
          category: 'FileManager',
        );
      }
    }

    // Add Dart script directory templates if available and not in product mode
    if (!isProductMode) {
      try {
        final dartScriptPath = platform.scriptPath;
        if (dartScriptPath == null) {
          throw Exception("Dart script path is null");
        }
        final dartScriptDir = path.dirname(dartScriptPath);
        Logger.debugLazy(
          () => "Using Dart script directory: $dartScriptDir",
          category: 'FileManager',
        );

        // Add Dart script directory templates at the beginning to prioritize them
        if (!templates.contains('$dartScriptDir/?.lua')) {
          templates.insert(0, '$dartScriptDir/?/init.lua');
          templates.insert(0, '$dartScriptDir/?.lua');
          Logger.debugLazy(
            () =>
                "Added Dart script directory templates to beginning of search path",
            category: 'FileManager',
          );
        }
      } catch (e) {
        Logger.debugLazy(
          () => "Error getting Dart script directory: $e",
          category: 'FileManager',
        );
      }
    } else {
      Logger.debugLazy(
        () =>
            "Running as compiled executable, skipping Platform.script path resolution in resolveModulePath",
        category: 'FileManager',
      );
    }

    // Try each template
    for (final template in templates) {
      // Replace ? with module name (with dots converted to path separators)
      final modNameWithSep = normalizedModuleName.replaceAll(
        '.',
        path.separator,
      );
      final fileName = path.normalize(template.replaceAll('?', modNameWithSep));

      Logger.debugLazy(
        () => "Trying template: $template -> $fileName",
        category: 'FileManager',
      );

      // Check virtual files
      if (_virtualFiles.containsKey(fileName)) {
        Logger.debugLazy(
          () => "Module found in virtual files as '$fileName'",
          category: 'FileManager',
        );
        return fileName;
      }

      // Check physical files
      final file = await _fileExists(fileName);
      if (file) {
        Logger.debugLazy(
          () => "Module found in physical files as '$fileName'",
          category: 'FileManager',
        );
        return fileName;
      }

      // Try glob pattern matching for this template
      try {
        final directory = path.dirname(fileName);
        final pattern = path.basename(fileName);

        // Check if directory exists before trying to list it
        final dir = await _directoryExists(directory);
        if (dir) {
          final entities = await _listDirectory(directory);

          for (final entity in entities) {
            if (await _fileExists(entity)) {
              final basename = path.basename(entity);
              if (_matchesGlobPattern(basename, pattern)) {
                Logger.debugLazy(
                  () => "Module found via glob as '$entity'",
                  category: 'FileManager',
                );

                // Track the resolved glob
                final absolutePath = path.normalize(path.absolute(entity));
                _addResolvedGlob(
                  path.normalize(path.join(directory, pattern)),
                  absolutePath,
                );

                return entity;
              }
            }
          }
        } else {
          Logger.debugLazy(
            () => "DEBUG: Directory $directory does not exist",
            category: "FileManager",
          );
        }
      } catch (e) {
        Logger.debugLazy(
          () => "Error with glob pattern '$fileName': $e",
          category: 'FileManager',
        );
      }
    }

    // Try with search paths and extensions as a fallback
    for (final searchPath in _searchPaths) {
      // First try with dots converted to separators
      final modNameWithSep = normalizedModuleName.replaceAll(
        '.',
        path.separator,
      );

      for (final ext in extensions) {
        final paths = [
          path.normalize(path.join(searchPath, normalizedModuleName + ext)),
          path.normalize(path.join(searchPath, modNameWithSep + ext)),
        ];

        for (final fullPath in paths) {
          if (_virtualFiles.containsKey(fullPath)) {
            Logger.debugLazy(
              () =>
                  "Module found in virtual files with search path as '$fullPath'",
              category: 'FileManager',
            );
            return fullPath;
          }

          final file = await _fileExists(fullPath);
          if (file) {
            Logger.debugLazy(
              () =>
                  "Module found in physical files with search path as '$fullPath'",
              category: 'FileManager',
            );
            return fullPath;
          }

          // Try glob pattern matching for this path
          try {
            final directory = path.dirname(fullPath);
            final pattern = path.basename(fullPath);

            // Check if directory exists before trying to list it
            final dir = await _directoryExists(directory);
            if (dir) {
              final entities = await _listDirectory(directory);
              Logger.debugLazy(
                () =>
                    "DEBUG: Found ${entities.length} files/directories in "
                    '$directory',
                category: 'FileManager',
              );

              for (final entity in entities) {
                if (await _fileExists(entity)) {
                  final basename = path.basename(entity);
                  if (_matchesGlobPattern(basename, pattern)) {
                    Logger.debugLazy(
                      () =>
                          "Module found via glob with search path as '$entity'",
                      category: 'FileManager',
                    );

                    // Track the resolved glob
                    final absolutePath = path.normalize(path.absolute(entity));
                    _addResolvedGlob(
                      path.normalize(path.join(directory, pattern)),
                      absolutePath,
                    );

                    return entity;
                  }
                }
              }
            }
          } catch (e) {
            // If directory doesn't exist or can't be accessed, just continue
            Logger.debugLazy(
              () => "Error with glob pattern '$fullPath': $e",
              category: 'FileManager',
            );
          }
        }
      }
    }

    // Try special directories that might contain modules
    final specialDirs = [
      // Current directory and its subdirectories
      _getCurrentDirectory(),
      path.join(_getCurrentDirectory() ?? '', 'test'),
      path.join(_getCurrentDirectory() ?? '', '.lua-tests'),
    ];

    // Add project root directories if not in product mode
    if (!isProductMode) {
      try {
        final projectRoot = path.dirname(
          path.dirname(platform.scriptPath ?? ''),
        );
        specialDirs.addAll([
          // Project root and its subdirectories
          projectRoot,
          path.join(projectRoot, 'test'),
          path.join(projectRoot, '.lua-tests'),
        ]);
      } catch (e) {
        Logger.debugLazy(
          () => "Error adding project root special directories: $e",
          category: 'FileManager',
        );
      }
    }

    for (final dir in specialDirs) {
      try {
        final directory = await _directoryExists(dir ?? '');
        if (directory) {
          // Try with dots converted to separators
          final modNameWithSep = normalizedModuleName.replaceAll(
            '.',
            path.separator,
          );

          for (final ext in extensions) {
            final paths = [
              path.normalize(path.join(dir ?? '', normalizedModuleName + ext)),
              path.normalize(path.join(dir ?? '', modNameWithSep + ext)),
            ];

            for (final fullPath in paths) {
              final file = await _fileExists(fullPath);
              if (file) {
                return fullPath;
              }
            }
          }
        }
      } catch (e) {
        //TODO do something here
      }
    }

    Logger.debugLazy(
      () => "Module '$moduleName' not found",
      category: 'FileManager',
    );
    return null;
  }

  // Helper method to get package.path
  String? _getPackagePath() {
    // Try to get package.path from the interpreter's globals
    if (_interpreter != null) {
      final packageTable = _interpreter!.globals.get('package');
      final rawPackageTable = rawLuaSlot(packageTable);
      if (rawPackageTable is Map && rawPackageTable.containsKey('path')) {
        final rawPath = rawLuaSlot(rawPackageTable['path']);
        if (rawPath is String || rawPath is LuaString) {
          return rawPath.toString();
        }
        // If path is not a string, return default path instead of throwing an
        // error. This matches Lua's behavior when package.path is non-string.
        Logger.debugLazy(
          () =>
              "package.path is not a string (${rawPath.runtimeType}), using default path",
          category: 'FileManager',
        );
        return "./?.lua;./?/init.lua";
      }
    }
    return null;
  }

  // Helper method to match a filename against a glob pattern
  bool _matchesGlobPattern(String filename, String pattern) {
    // Convert glob pattern to RegExp
    // Replace * with .* and ? with .
    // Escape other special regex characters
    String regexPattern = pattern
        .replaceAll('.', '\\.')
        .replaceAll('*', '.*')
        .replaceAll('?', '.');

    // Anchor the pattern to match the whole string
    regexPattern = '^$regexPattern\$';

    try {
      final regex = RegExp(regexPattern);
      final matches = regex.hasMatch(filename);
      return matches;
    } catch (e) {
      Logger.debugLazy(
        () => "Error creating regex from pattern '$pattern': $e",
        category: 'FileManager',
      );
      return false;
    }
  }

  /// Prints all the resolved globs for debugging
  void printResolvedGlobs() {
    if (_resolvedGlobs.isEmpty) {
      print("No globs were resolved during the last module resolution");
      return;
    }

    print("\n=== Resolved Globs ===");
    for (int i = 0; i < _resolvedGlobs.length; i++) {
      final glob = _resolvedGlobs[i];
      print("${i + 1}. Pattern: ${glob['pattern']}");
      print("   Resolved to: ${glob['resolved']}");
    }
    print("=====================\n");
  }

  /// Resolves a module path to an absolute path.
  ///
  /// This method takes a module path (which may be relative) and resolves it to an absolute path
  /// using various strategies:
  /// 1. If the path is already absolute, it's returned as is
  /// 2. If a current script path is available, it tries to resolve relative to that
  /// 3. It tries to resolve relative to the current working directory
  /// 4. If not in product mode, it tries to resolve relative to the Dart script path
  /// 5. As a last resort, it converts the path to a simple absolute path
  ///
  /// [modulePath] - The module path to resolve
  /// Returns the resolved absolute path
  String resolveAbsoluteModulePath(String modulePath) {
    final normalizedModulePath = path.normalize(modulePath);

    // If the path is already absolute, return it as is
    if (path.isAbsolute(normalizedModulePath)) {
      Logger.debugLazy(
        () => "Module path is already absolute: $normalizedModulePath",
        category: 'FileManager',
      );
      return normalizedModulePath;
    }

    // Try different strategies to resolve the path
    try {
      // First try relative to the current script path if available
      if (_interpreter?.currentScriptPath != null) {
        final scriptDir = path.dirname(_interpreter!.currentScriptPath!);
        final resolvedPath = path.normalize(
          path.join(scriptDir, normalizedModulePath),
        );
        Logger.debugLazy(
          () =>
              "Resolved module path relative to current script: $resolvedPath",
          category: 'FileManager',
        );
        return resolvedPath;
      }

      // Then try relative to the current working directory
      try {
        final currentDir = _getCurrentDirectory();
        if (currentDir == null) {
          throw Exception("Current directory is null");
        }
        final resolvedPath = path.normalize(
          path.join(currentDir, normalizedModulePath),
        );
        Logger.debugLazy(
          () =>
              "Resolved module path relative to current directory: $resolvedPath",
          category: 'FileManager',
        );
        return resolvedPath;
      } catch (e) {
        // If that fails, try relative to the Dart script path
        try {
          // Only use Platform.script if not in product mode
          if (!isProductMode) {
            final dartScriptPath = platform.scriptPath;
            if (dartScriptPath == null) {
              throw Exception("Dart script path is null");
            }
            final dartScriptDir = path.dirname(dartScriptPath);
            final resolvedPath = path.normalize(
              path.join(dartScriptDir, normalizedModulePath),
            );
            Logger.debugLazy(
              () =>
                  "Resolved module path relative to Dart script: $resolvedPath",
              category: 'FileManager',
            );
            return resolvedPath;
          } else {
            Logger.debugLazy(
              () =>
                  "Running as compiled executable, skipping Platform.script path resolution",
              category: 'FileManager',
            );
            // In product mode, skip Platform.script and use simple absolute path
            final resolvedPath = path.normalize(
              path.absolute(normalizedModulePath),
            );
            Logger.debugLazy(
              () => "Using simple absolute path in product mode: $resolvedPath",
              category: 'FileManager',
            );
            return resolvedPath;
          }
        } catch (e2) {
          // Fallback to simple absolute path
          final resolvedPath = path.normalize(
            path.absolute(normalizedModulePath),
          );
          Logger.debugLazy(
            () =>
                "Error resolving module path, using simple absolute path: $resolvedPath",
            category: 'FileManager',
          );
          return resolvedPath;
        }
      }
    } catch (e) {
      // Fallback to simple absolute path
      final resolvedPath = path.normalize(path.absolute(normalizedModulePath));
      Logger.debugLazy(
        () =>
            "Error resolving module path: $e, using simple absolute path: $resolvedPath",
        category: 'FileManager',
      );
      return resolvedPath;
    }
  }

  String? _getCurrentDirectory() =>
      fs.getCurrentDirectory(interpreter: _filesystemRuntime);

  Future<bool> _fileExists(String filePath) =>
      fs.fileExists(filePath, interpreter: _filesystemRuntime);

  Future<bool> _directoryExists(String directoryPath) =>
      fs.directoryExists(directoryPath, interpreter: _filesystemRuntime);

  Future<List<int>?> _readFileAsBytes(String filePath) =>
      fs.readFileAsBytes(filePath, interpreter: _filesystemRuntime);

  Future<List<String>> _listDirectory(String directoryPath) =>
      fs.listDirectory(directoryPath, interpreter: _filesystemRuntime);
}
