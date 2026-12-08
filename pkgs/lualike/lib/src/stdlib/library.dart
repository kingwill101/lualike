import 'dart:collection';

import 'package:lualike/src/builtin_function.dart';
import 'package:lualike/src/environment.dart';
import 'package:lualike/src/runtime/lua_runtime.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/stdlib/doc.dart';
import 'package:lualike/src/value.dart';
import 'metatables.dart' show MetaTable;

/// Abstract base class for organizing standard library functions.
///
/// Extend this class to register a reusable namespaced or global library with a
/// [LuaRuntime]. LuaLike's built-in `string`, `table`, `math`, and `debug`
/// libraries all implement this interface.
///
/// A library with a non-empty [name] is installed as a table and can be loaded
/// lazily through [LibraryRegistry]. A library with an empty [name] injects its
/// functions directly into the global environment, which is how the base
/// library is modeled.
abstract class Library {
  /// The public Lua name for this library, such as `string` or `math`.
  ///
  /// Return an empty string for libraries that should populate the global
  /// namespace instead of a namespaced table.
  String get name;

  /// The runtime currently initializing this library.
  ///
  /// LuaLike sets this field before calling [registerFunctions]. Most custom
  /// libraries can access the runtime through [LibraryContext.interpreter] and
  /// do not need to retain this field directly.
  LuaRuntime? interpreter;

  /// Documentation metadata registered via [LibraryRegistrationContext.describe]
  /// during [registerFunctions].  Populated automatically — subclasses do not
  /// normally touch this field directly.
  final Map<String, FunctionDoc> _docs = {};

  /// Table schema documentation registered via
  /// [LibraryRegistrationContext.describeTable] during [registerFunctions].
  final Map<String, TableDoc> _tableDocs = {};

  /// Alias documentation registered via
  /// [LibraryRegistrationContext.describeAlias].
  final Map<String, AliasDoc> _aliasDocs = {};

  /// Enum documentation registered via
  /// [LibraryRegistrationContext.describeEnum].
  final Map<String, EnumDoc> _enumDocs = {};

  /// Value/constant documentation registered via
  /// [LibraryRegistrationContext.describeValue].
  final Map<String, ValueDoc> _valueDocs = {};

  /// Returns the documentation metadata collected for this library's exported
  /// values.
  Map<String, FunctionDoc> getDocs() => Map.unmodifiable(_docs);

  /// Returns the table schema documentation collected for this library.
  Map<String, TableDoc> getTableDocs() => Map.unmodifiable(_tableDocs);

  /// Returns the alias documentation collected for this library.
  Map<String, AliasDoc> getAliasDocs() => Map.unmodifiable(_aliasDocs);

  /// Returns the enum documentation collected for this library.
  Map<String, EnumDoc> getEnumDocs() => Map.unmodifiable(_enumDocs);

  /// Returns the value/constant documentation collected for this library.
  Map<String, ValueDoc> getValueDocs() => Map.unmodifiable(_valueDocs);

  /// A short description of the library for use in generated documentation.
  ///
  /// Override in concrete library classes.  Returning an empty string is fine —
  /// the doc generator will simply skip the description section.
  String get description => '';

  /// Optional metamethods attached to the exported library table.
  ///
  /// Override this when the library itself should behave like an object with
  /// custom indexing, call behavior, or other metatable-driven operations.
  Map<String, Function>? getMetamethods(LuaRuntime interpreter) => null;

  /// Register all functions for this library.
  ///
  /// Use [LibraryRegistrationContext.define] to add functions or constants to
  /// this library. Registration happens once per runtime.
  void registerFunctions(LibraryRegistrationContext context);
}

/// Registration context passed to [Library.registerFunctions].
///
/// This exposes the active [environment] and [interpreter] so library code can
/// look up globals, cache helpers, or create runtime-aware builtins.
class LibraryContext {
  /// The environment receiving this library's exported values.
  final Environment environment;

  /// The runtime performing registration.
  final LuaRuntime? interpreter;

  /// Creates a registration context for a specific [environment].
  LibraryContext({required this.environment, this.interpreter});

  /// The active runtime, exposed with the legacy `vm` name for older code.
  LuaRuntime? get vm => interpreter;
}

/// Builds [BuiltinFunction] instances bound to a registration context.
///
/// Use this when a native function should participate in runtime services such
/// as cached primitive values through [BuiltinFunction.primitiveValue].
class BuiltinFunctionBuilder {
  final LibraryContext _context;

  /// Creates a builder that binds new functions to [_context].
  BuiltinFunctionBuilder(this._context);

  /// Creates a [BuiltinFunction] that keeps the active runtime reference.
  ///
  /// This is the preferred path for native functions that create many scalar
  /// values and want to reuse cached wrappers where available.
  BuiltinFunction create(Object? Function(List<Object?> args) implementation) {
    final interpreter = _context.vm;
    if (interpreter == null) {
      throw StateError('No interpreter available in context');
    }
    return _BuiltinFunctionImpl(interpreter, implementation);
  }

  /// Creates a [Value]-wrapped function without attaching interpreter context.
  ///
  /// This is mainly useful for backwards compatibility with older builtins that
  /// do not need runtime-aware helpers.
  Value createSimple(Object? Function(List<Object?> args) implementation) {
    return Value(implementation);
  }
}

/// Internal [BuiltinFunction] wrapper created by [BuiltinFunctionBuilder].
class _BuiltinFunctionImpl extends BuiltinFunction {
  final Object? Function(List<Object?> args) _implementation;

  _BuiltinFunctionImpl(super.interpreter, this._implementation);

  @override
  Object? call(List<Object?> args) {
    return _implementation(args);
  }
}

/// Registry for all standard and user-defined libraries in a runtime.
///
/// A [LuaRuntime] owns a single registry. Register a [Library] instance and
/// then call [initializeLibrary], [initializeLibraryByName], or
/// [initializeAll] to expose it to scripts.
class LibraryRegistry {
  final List<Library> _libraries = [];
  final List<Library> _globalLibraries = [];
  final List<Library> _namespacedLibraries = [];
  final Map<String, Library> _librariesByName = {};
  final Set<Library> _initialized = {};
  final LuaRuntime _interpreter;

  LibraryRegistry(this._interpreter);

  /// The libraries registered with this runtime in registration order.
  List<Library> get libraries => List.unmodifiable(_libraries);

  /// Registered libraries that populate the global environment, in order.
  List<Library> get globalLibraries => List.unmodifiable(_globalLibraries);

  /// Registered libraries exposed under a namespace, in order.
  List<Library> get namespacedLibraries =>
      List.unmodifiable(_namespacedLibraries);

  /// Returns the registered library named [name], if present.
  Library? findByName(String name) => _librariesByName[name];

  /// Registers [library] with this runtime.
  ///
  /// Registration does not expose the library immediately. Call one of the
  /// initialization methods to populate globals or library tables.
  void register(Library library) {
    _libraries.add(library);
    if (library.name.isNotEmpty) {
      _namespacedLibraries.add(library);
      _librariesByName[library.name] = library;
    } else {
      _globalLibraries.add(library);
    }
  }

  /// Initializes every registered library.
  void initializeAll() {
    for (final library in _libraries) {
      initializeLibrary(library);
    }
  }

  /// Initialize a specific library by name (if registered).
  Value? initializeLibraryByName(String name) {
    final library = _librariesByName[name];
    if (library == null) {
      return null;
    }
    return initializeLibrary(library);
  }

  /// Initialize the provided library instance if it hasn't been already.
  ///
  /// Returns the exported library table for namespaced libraries and `null` for
  /// global libraries.
  Value? initializeLibrary(Library library) {
    if (_initialized.contains(library)) {
      if (library.name.isEmpty) {
        return null;
      }
      final existing = _interpreter.getCurrentEnv().get(library.name);
      return existing is Value ? existing : null;
    }

    final context = LibraryContext(
      environment: _interpreter.getCurrentEnv(),
      interpreter: _interpreter,
    );

    final value = _initializeLibrary(library, context);
    _initialized.add(library);
    return value;
  }

  Value? _initializeLibrary(Library library, LibraryContext context) {
    // Set the interpreter on the library
    library.interpreter = context.interpreter;

    // Create a table for this library's functions
    final libraryTable = <String, dynamic>{};

    // Temporarily store functions in a map during registration
    final functionMap = <String, dynamic>{};
    final tempContext = LibraryRegistrationContext._internal(
      context,
      functionMap,
      library,
    );

    // Register the library's functions
    library.registerFunctions(tempContext);

    // Copy functions to the library table
    libraryTable.addAll(functionMap);

    // Auto-collect docs from BuiltinFunction subclasses
    for (final entry in functionMap.entries) {
      final unwrapped = switch (entry.value) {
        final Value v => v.raw,
        final dynamic d => d,
      };
      if (unwrapped is BuiltinFunction) {
        final doc = unwrapped.doc;
        if (doc != null) {
          library._docs.putIfAbsent(entry.key, () => doc);
        }
      } else {
        // Not a BuiltinFunction, also not a doc we can auto-collect.
        // Docs for non-BuiltinFunction values must be added via describe().
      }
    }

    // Handle base library (global functions) vs namespaced libraries
    if (library.name.isEmpty) {
      // Base library: define functions directly in global environment
      functionMap.forEach((name, function) {
        context.environment.define(name, function);
      });
      return null;
    }

    // Namespaced library: create library table
    final metamethods = context.interpreter != null
        ? library.getMetamethods(context.interpreter!)
        : null;
    final libraryValue = metamethods != null
        ? Value(
            libraryTable,
            metatable: metamethods,
            interpreter: context.interpreter,
          )
        : Value(libraryTable, interpreter: context.interpreter);

    final existing = context.environment.get(library.name);
    final rawExisting = rawLuaSlot(existing);
    if (existing is Value && rawExisting is LazyLibraryMap) {
      // Reuse the existing Value so any cached references continue to work.
      rawExisting.attach(libraryValue);
      existing.raw = rawLuaSlot(libraryValue);
      existing.metatable = libraryValue.metatable;
      existing.metatableRef = libraryValue.metatableRef;
      existing.functionName = libraryValue.functionName;
      existing.interpreter ??= context.interpreter;
      context.environment.define(library.name, existing);
      _updatePackageLoaded(context.environment, library.name, existing);
      return existing;
    }

    context.environment.define(library.name, libraryValue);
    _updatePackageLoaded(context.environment, library.name, libraryValue);
    return libraryValue;
  }
}

void _updatePackageLoaded(
  Environment env,
  String libraryName,
  Value libraryValue,
) {
  if (libraryName.isEmpty) {
    return;
  }
  final packageValue = env.get('package');
  final packageMap = rawLuaSlot(packageValue);
  if (packageMap is! Map) {
    return;
  }
  final loaded = packageMap['loaded'];
  final loadedMap = rawLuaSlot(loaded);
  if (loadedMap is! Map) {
    return;
  }
  loadedMap[libraryName] = libraryValue;
  if (libraryName == 'string') {
    MetaTable.refreshStringCache();
  }
}

class LazyLibraryMap extends MapBase<String, dynamic> {
  /// Creates a lazy view that initializes [libraryName] on first access.
  LazyLibraryMap({
    required this.env,
    required this.registry,
    required this.libraryName,
  });

  final Environment env;
  final LibraryRegistry registry;
  final String libraryName;

  Map<String, dynamic>? _resolved;
  bool _loading = false;

  Map<String, dynamic> _ensureResolved() {
    if (_resolved != null) {
      return _resolved!;
    }
    if (_loading) {
      return <String, dynamic>{};
    }
    _loading = true;
    final initialized = registry.initializeLibraryByName(libraryName);
    final rawInitialized = rawLuaSlot(initialized);
    if (rawInitialized is Map) {
      _resolved = rawInitialized as Map<String, dynamic>;
    }
    if (_resolved != null) {
      _loading = false;
      return _resolved!;
    }
    final value = env.get(libraryName);
    final rawValue = rawLuaSlot(value);
    if (rawValue is Map) {
      _resolved = rawValue as Map<String, dynamic>;
    } else {
      _resolved = <String, dynamic>{};
    }
    _loading = false;
    return _resolved!;
  }

  void attach(Value value) {
    final rawValue = rawLuaSlot(value);
    if (rawValue is Map) {
      _resolved = rawValue as Map<String, dynamic>;
    }
  }

  @override
  Iterable<String> get keys => _ensureResolved().keys;

  @override
  Iterable<dynamic> get values => _ensureResolved().values;

  @override
  bool containsKey(Object? key) {
    return _ensureResolved().containsKey(key);
  }

  @override
  dynamic operator [](Object? key) => _ensureResolved()[key];

  @override
  void operator []=(String key, dynamic value) {
    _ensureResolved()[key] = value;
  }

  @override
  void clear() => _ensureResolved().clear();

  @override
  dynamic remove(Object? key) => _ensureResolved().remove(key);
}

/// Registration context that collects the exported values for a [Library].
class LibraryRegistrationContext extends LibraryContext {
  final Map<String, dynamic> _functionMap;
  final Library _library;

  LibraryRegistrationContext._internal(
    LibraryContext base,
    this._functionMap,
    this._library,
  ) : super(environment: base.environment, interpreter: base.interpreter);

  /// Attaches documentation metadata to an exported [name] without the need to
  /// create a dedicated [BuiltinFunction] subclass.
  ///
  /// Use this for constants, plain closures, or any value registered with
  /// [define] that does not override [BuiltinFunction.doc].
  void describe(String name, FunctionDoc doc) {
    _library._docs[name] = doc;
  }

  /// Registers a [TableDoc] describing the shape of a Lua table value exported
  /// by this library.
  ///
  /// Use this to document configuration tables, plugin manifests, UI setting
  /// schemas, or any other structured table type that scripts interact with.
  void describeTable(String name, TableDoc doc) {
    _library._tableDocs[name] = doc;
  }

  /// Registers an [AliasDoc] describing a type alias exported by this library.
  ///
  /// Aliases can be simple (`---@alias userID integer`) or string literal
  /// unions with multi-line variants (`---@alias DeviceSide ---| '"left"'`).
  void describeAlias(String name, AliasDoc doc) {
    _library._aliasDocs[name] = doc;
  }

  /// Registers an [EnumDoc] describing an enum table exported by this library.
  ///
  /// Enums are Lua tables usable at runtime, as opposed to [AliasDoc] which are
  /// compile-time type definitions.
  void describeEnum(String name, EnumDoc doc) {
    _library._enumDocs[name] = doc;
  }

  /// Registers a [ValueDoc] describing a constant or typed global value
  /// exported by this library.
  ///
  /// Use this for scalar constants like `math.pi`, version strings like
  /// `_VERSION`, or any exported value that is not a function, table, alias,
  /// or enum.
  void describeValue(String name, ValueDoc doc) {
    _library._valueDocs[name] = doc;
  }

  /// Defines an exported value under [name].
  ///
  /// When [descriptorOrValue] is a [DocDescriptor], the descriptor carries both
  /// the documentation metadata and optionally the runtime value:
  ///
  /// ```dart
  /// context.define('echo', FunctionDescriptor(
  ///   summary: 'Echoes input.',
  ///   params: [DocParam('v', 'any', 'Value.')],
  ///   category: 'base',
  ///   rawValue: (args) => args.first,
  /// ));
  ///
  /// context.define('pi', ConstantDescriptor(
  ///   summary: 'The value of π.',
  ///   type: 'number',
  ///   rawValue: 3.1415,
  /// ));
  ///
  /// context.define('DeviceSide', AliasDescriptor(
  ///   name: 'DeviceSide',
  ///   variants: [AliasVariant(value: 'left')],
  /// ));
  /// ```
  ///
  /// When [descriptorOrValue] is a raw value (e.g. a [BuiltinFunction] or
  /// [Function] closure), it is stored directly in the library table. Any
  /// documentation from [BuiltinFunction.doc] is auto-collected during
  /// initialization.
  ///
  /// For registering documentation separately from a value, the [describe],
  /// [describeValue], [describeAlias], [describeEnum], and [describeTable]
  /// methods are still available.
  void define(String name, Object? descriptorOrValue) {
    if (descriptorOrValue is DocDescriptor) {
      _defineWithDescriptor(name, descriptorOrValue);
    } else {
      _defineRaw(name, descriptorOrValue);
    }
  }

  void _defineRaw(String name, Object? value) {
    if ((value is BuiltinFunction || value is Function) && value is! Value) {
      _functionMap[name] = Value(
        value,
        functionName: name,
        interpreter: interpreter,
      );
    } else {
      _functionMap[name] = value;
    }
  }

  void _defineWithDescriptor(String name, DocDescriptor descriptor) {
    switch (descriptor) {
      case FunctionDescriptor(:final doc, :final rawValue):
        if (rawValue != null) {
          if (rawValue is BuiltinFunction || rawValue is Function) {
            _functionMap[name] = Value(
              rawValue,
              functionName: name,
              interpreter: interpreter,
            );
          } else {
            _functionMap[name] = rawValue;
          }
        }
        if (doc.summary.isNotEmpty) {
          _library._docs[name] = doc;
        }
      case ConstantDescriptor(:final doc, :final rawValue):
        if (rawValue != null) {
          _functionMap[name] = rawValue;
        }
        _library._valueDocs[name] = doc;
      case AliasDescriptor(:final doc):
        _library._aliasDocs[name] = doc;
      case EnumDescriptor(:final doc):
        _library._enumDocs[name] = doc;
      case TableDescriptor(:final doc):
        _library._tableDocs[name] = doc;
    }
  }
}
