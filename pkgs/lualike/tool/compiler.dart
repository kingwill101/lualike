import 'dart:convert' show utf8, LineSplitter;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:artisanal/style.dart';
import 'package:path/path.dart' as path;

import 'test.dart' show console;
import 'utils.dart';

/// Result of a smart compilation attempt.
final class SmartCompileResult {
  const SmartCompileResult({
    required this.success,
    required this.recompiled,
    this.executablePath,
  });

  /// Whether the binary is usable after the operation.
  final bool success;

  /// Whether this call actually rebuilt the binary.
  final bool recompiled;

  /// Executable that callers should launch after a successful build.
  final String? executablePath;
}

/// Smart compilation system that only recompiles when source files change
class SmartCompiler {
  final String projectRoot;
  final String cacheDir;
  final String binaryName;
  final List<String> sourceDirectories;
  final String dartPath;
  final String target;

  SmartCompiler({
    required this.projectRoot,
    this.cacheDir = '.build_cache',
    String binaryName = 'lualike',
    this.sourceDirectories = const [
      'bin',
      'lib',
      '../lualike_ffi/lib',
      '../lualike_ffi/native',
      '../lualike_ffi/hook',
    ],
    String dartPath = 'dart',
    this.target = 'bin/main.dart',
  }) : binaryName = getExecutableName(binaryName),
       dartPath = getExecutableName(dartPath);

  String get _resolvedBinaryPath => path.normalize(
    path.isAbsolute(binaryName)
        ? binaryName
        : path.join(projectRoot, binaryName),
  );

  String get _cacheNamespace {
    final baseName = path
        .basename(binaryName)
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');
    final digest = sha256
        // A custom launcher path may be reused for distinct entry points.
        .convert(
          utf8.encode('$_resolvedBinaryPath\u0000${path.normalize(target)}'),
        )
        .toString()
        .substring(0, 12);
    return '${baseName}_$digest';
  }

  String get _cachePath => path.join(cacheDir, _cacheNamespace);

  String get _hashFilePath => path.join(_cachePath, 'source_hash.txt');

  String get _bundleOutputPath => path.join(_cachePath, 'native_build');

  String get _binaryPath => path.join(
    _bundleOutputPath,
    'bundle',
    'bin',
    getExecutableName(path.basenameWithoutExtension(target)),
  );

  String get _launcherPath => _resolvedBinaryPath;

  String get _compileTimeFilePath => path.join(_cachePath, 'compile_time.txt');

  /// Calculate hash of all source files in the specified directories
  Future<(String, Map<String, dynamic>)> _calculateSourceHash() async {
    final hasher = sha256;
    final files = <File>[];
    var totalFiles = 0;
    var totalSize = 0;
    var skippedFiles = 0;
    final dirStats = <String, int>{};

    // Collect all Dart files from source directories
    for (final dirName in sourceDirectories) {
      final sourceFile = File(path.join(projectRoot, dirName));
      if (await sourceFile.exists()) {
        files.add(sourceFile);
        totalFiles++;
        dirStats[dirName] = 1;
        continue;
      }
      final dir = Directory(path.join(projectRoot, dirName));
      var dirFileCount = 0;
      if (await dir.exists()) {
        await for (final entity in dir.list(recursive: true)) {
          if (entity is File && _isTrackedSource(entity.path)) {
            files.add(entity);
            totalFiles++;
            dirFileCount++;
          }
        }
      }
      dirStats[dirName] = dirFileCount;
    }

    // Sort files by path for consistent hashing
    files.sort((a, b) => a.path.compareTo(b.path));

    // Hash file contents and metadata
    final bytes = <int>[];

    for (final file in files) {
      try {
        final content = await file.readAsBytes();
        final stat = await file.stat();
        totalSize += content.length;

        // Include file path, content, and modification time in hash
        bytes.addAll(utf8.encode(file.path));
        bytes.addAll(content);
        bytes.addAll(
          utf8.encode(stat.modified.millisecondsSinceEpoch.toString()),
        );
      } catch (e) {
        // Skip files that can't be read
        skippedFiles++;
        continue;
      }
    }

    final digest = hasher.convert(bytes);
    final stats = {
      'total_files': totalFiles,
      'total_size_bytes': totalSize,
      'total_size_kb': (totalSize / 1024).round(),
      'skipped_files': skippedFiles,
      'hash_data_size': bytes.length,
      'dir_breakdown': dirStats,
    };

    return (digest.toString(), stats);
  }

  /// Read the cached hash from previous compilation
  Future<String?> _readCachedHash() async {
    try {
      final file = File(_hashFilePath);
      if (await file.exists()) {
        return await file.readAsString();
      }
    } catch (e) {
      // Ignore errors reading cache
    }
    return null;
  }

  /// Save the current hash to cache
  Future<void> _saveCachedHash(String hash) async {
    try {
      final file = File(_hashFilePath);
      await file.parent.create(recursive: true);
      await file.writeAsString(hash);
    } catch (e) {
      // Ignore errors writing cache
    }
  }

  /// Read the cached compilation time
  Future<Duration?> _readCachedCompileTime() async {
    try {
      final file = File(_compileTimeFilePath);
      if (await file.exists()) {
        final timeMs = int.parse(await file.readAsString());
        return Duration(milliseconds: timeMs);
      }
    } catch (e) {
      // Ignore errors reading cache
    }
    return null;
  }

  /// Save the compilation time to cache
  Future<void> _saveCachedCompileTime(Duration time) async {
    try {
      final file = File(_compileTimeFilePath);
      await file.parent.create(recursive: true);
      await file.writeAsString(time.inMilliseconds.toString());
    } catch (e) {
      // Ignore errors writing cache
    }
  }

  /// Check if binary exists and is newer than source files
  Future<bool> _isBinaryUpToDate() async {
    final binary = File(_binaryPath);
    if (!await binary.exists()) {
      return false;
    }

    try {
      final binaryStat = await binary.stat();

      // Check if any source file is newer than the binary
      for (final dirName in sourceDirectories) {
        final sourceFile = File(path.join(projectRoot, dirName));
        if (await sourceFile.exists()) {
          if ((await sourceFile.stat()).modified.isAfter(binaryStat.modified)) {
            return false;
          }
          continue;
        }
        final dir = Directory(path.join(projectRoot, dirName));
        if (await dir.exists()) {
          await for (final entity in dir.list(recursive: true)) {
            if (entity is File && _isTrackedSource(entity.path)) {
              final fileStat = await entity.stat();
              if (fileStat.modified.isAfter(binaryStat.modified)) {
                return false;
              }
            }
          }
        }
      }
      return true;
    } catch (e) {
      return false;
    }
  }

  /// Perform the actual compilation
  Future<bool> _compile() async {
    console.writeln(
      Style().foreground(Colors.cyan).render('Compiling $binaryName...'),
    );

    console.write(
      Style().foreground(Colors.blue).render('Using Dart executable: '),
    );
    console.writeln(dartPath);

    final stopwatch = Stopwatch()..start();
    final environment = Map<String, String>.from(Platform.environment);
    for (final name in const ['TMP', 'TEMP', 'TMPDIR']) {
      final configured = environment[name];
      if (configured == null ||
          configured.isEmpty ||
          path.isAbsolute(configured)) {
        continue;
      }
      final absolute = path.absolute(projectRoot, configured);
      Directory(absolute).createSync(recursive: true);
      environment[name] = absolute;
    }

    final process = await Process.start(
      dartPath,
      [
        'build',
        'cli',
        '--output',
        _bundleOutputPath,
        '--target',
        target,
        '--verbosity',
        'warning',
      ],
      workingDirectory: projectRoot,
      environment: environment,
    );

    // Stream output in real-time
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => console.writeln('  $line'));

    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          console.writeln(
            Style().foreground(Colors.red).render('  ERROR: $line'),
          );
        });

    final exitCode = await process.exitCode;
    stopwatch.stop();

    if (exitCode == 0) {
      await _installLauncher();
      console.writeln(
        Style()
            .foreground(Colors.green)
            .render(
              '✓ Compilation successful in ${stopwatch.elapsed.inMilliseconds}ms',
            ),
      );
      return true;
    } else {
      console.writeln(
        Style().foreground(Colors.red).render('✗ Compilation failed'),
      );
      return false;
    }
  }

  /// Keeps the historical output path as a launcher for the native bundle.
  Future<void> _installLauncher() async {
    final launcherPath = path.absolute(_launcherPath);
    final bundledPath = path.absolute(_binaryPath);
    if (launcherPath == bundledPath) {
      return;
    }

    final launcherType = FileSystemEntity.typeSync(
      launcherPath,
      followLinks: false,
    );
    if (launcherType == FileSystemEntityType.link) {
      await Link(launcherPath).delete();
    } else if (launcherType != FileSystemEntityType.notFound) {
      await File(launcherPath).delete();
    }

    await Directory(path.dirname(launcherPath)).create(recursive: true);
    if (Platform.isWindows) {
      await File(bundledPath).copy(launcherPath);
    } else {
      await Link(launcherPath).create(bundledPath);
    }
  }

  /// Smart compile: only recompile if source files have changed
  Future<SmartCompileResult> smartCompile({bool force = false}) async {
    if (force) {
      console.writeln(
        Style().foreground(Colors.yellow).render('Force compilation requested'),
      );
      final compileStopwatch = Stopwatch()..start();
      final success = await _compile();
      compileStopwatch.stop();
      if (success) {
        final (hash, stats) = await _calculateSourceHash();
        await _saveCachedHash(hash);
        await _saveCachedCompileTime(compileStopwatch.elapsed);
        _logStats(stats, compileTime: compileStopwatch.elapsed);
      }
      return SmartCompileResult(
        success: success,
        recompiled: true,
        executablePath: success ? path.absolute(_binaryPath) : null,
      );
    }

    console.writeln(
      Style()
          .foreground(Colors.cyan)
          .render('Checking if recompilation is needed...'),
    );

    final stopwatch = Stopwatch()..start();

    // Calculate current source hash
    final (currentHash, stats) = await _calculateSourceHash();
    final cachedHash = await _readCachedHash();
    final cachedCompileTime = await _readCachedCompileTime();

    stopwatch.stop();

    // Determine cache status
    final cacheStatus = cachedHash == null
        ? 'no-cache'
        : (currentHash == cachedHash ? 'hit' : 'miss');

    // Log detailed stats
    _logStats(
      stats,
      hashTime: stopwatch.elapsed,
      cacheStatus: cacheStatus,
      lastCompileTime: cachedCompileTime,
    );

    // Check if hashes match
    if (currentHash == cachedHash) {
      // Additional check: ensure binary exists and is up to date
      if (await _isBinaryUpToDate()) {
        await _installLauncher();
        final style = Style().foreground(Colors.green);
        console.write(
          style.render('✓ Source files unchanged, using existing binary'),
        );
        if (cachedCompileTime != null) {
          console.info(
            style.render(' (saved ${cachedCompileTime.inSeconds}s)'),
          );
        }
        console.writeln('');
        return SmartCompileResult(
          success: true,
          recompiled: false,
          executablePath: path.absolute(_binaryPath),
        );
      } else {
        console.writeln(
          Style()
              .foreground(Colors.yellow)
              .render('Binary missing or outdated, recompiling...'),
        );
      }
    } else {
      console.writeln(
        Style()
            .foreground(Colors.yellow)
            .render('Source files changed, recompiling...'),
      );
    }

    // Recompile
    final compileStopwatch = Stopwatch()..start();
    final success = await _compile();
    compileStopwatch.stop();
    if (success) {
      await _saveCachedHash(currentHash);
      await _saveCachedCompileTime(compileStopwatch.elapsed);
    }

    return SmartCompileResult(
      success: success,
      recompiled: true,
      executablePath: success ? path.absolute(_binaryPath) : null,
    );
  }

  bool _isTrackedSource(String filePath) {
    return filePath.endsWith('.dart') ||
        filePath.endsWith('.c') ||
        filePath.endsWith('.zig') ||
        filePath.endsWith('.zon') ||
        filePath.endsWith('.h');
  }

  /// Log compilation statistics
  void _logStats(
    Map<String, dynamic> stats, {
    Duration? hashTime,
    String? cacheStatus,
    Duration? compileTime,
    Duration? lastCompileTime,
  }) {
    console.write(Style().foreground(Colors.cyan).render('📊 Stats: '));

    // Main stats
    console.write('${stats['total_files']} files, ${stats['total_size_kb']}KB');

    // Directory breakdown
    final dirBreakdown = stats['dir_breakdown'] as Map<String, int>;
    final dirInfo = dirBreakdown.entries
        .map((e) => '${e.key}:${e.value}')
        .join(',');
    console.write(' [$dirInfo]');

    if (stats['skipped_files'] > 0) {
      console.write(
        Style()
            .foreground(Colors.yellow)
            .render(' (${stats['skipped_files']} skipped)'),
      );
    }

    if (hashTime != null) {
      console.write(', hash: ${hashTime.inMilliseconds}ms');
    }

    if (cacheStatus != null) {
      console.write(', cache: ');
      switch (cacheStatus) {
        case 'hit':
          console.write(Style().foreground(Colors.green).render('HIT'));
          break;
        case 'miss':
          console.write(Style().foreground(Colors.yellow).render('MISS'));
          break;
        case 'no-cache':
          console.write(Style().foreground(Colors.red).render('NONE'));
          break;
      }
    }

    if (compileTime != null) {
      console.write(', compile: ${compileTime.inSeconds}s');
    }

    console.writeln('');
  }
}
