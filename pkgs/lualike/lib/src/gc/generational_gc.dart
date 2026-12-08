import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:lualike/lualike.dart';
import 'package:lualike/src/gc/gc.dart';
import 'package:lualike/src/gc/memory_credits.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/table_storage.dart';

/// Phases of incremental garbage collection
enum GCPhase { idle, marking, sweeping, finalizing }

/// Represents a generation of objects in the generational garbage collector.
///
/// In a generational garbage collector, objects are divided into different
/// generations based on their age. This class manages a collection of objects
/// belonging to the same generation.
class Generation {
  /// The objects belonging to this generation.
  final List<GCObject> objects = [];
  final Map<GCObject, int> _indexes = Map.identity();

  /// The age of this generation, incremented after each collection cycle.
  int age = 0;

  /// Adds an object to this generation.
  void add(GCObject obj) {
    if (_indexes.containsKey(obj)) {
      return;
    }
    _indexes[obj] = objects.length;
    objects.add(obj);
  }

  /// Removes an object from this generation.
  void remove(GCObject obj) {
    final index = _indexes.remove(obj);
    if (index == null) {
      return;
    }

    final lastIndex = objects.length - 1;
    final lastObject = objects.removeLast();
    if (index < lastIndex) {
      objects[index] = lastObject;
      _indexes[lastObject] = index;
    }
  }

  /// Returns whether this generation already tracks [obj].
  ///
  /// Membership is checked through the identity index rather than by scanning
  /// [objects], which keeps hot GC bookkeeping paths stable even when the
  /// generation grows large.
  bool contains(GCObject obj) => _indexes.containsKey(obj);

  void clear() {
    objects.clear();
    _indexes.clear();
  }

  // Sweep supplies the dead indices in ascending order after running free().
  // Keep survivor order and leave the unchanged prefix of the index alone.
  void _removeSweptObjects(List<int> dead) {
    if (dead.length == objects.length) {
      clear();
      return;
    }
    var write = dead.first;
    var nextDead = 0;
    for (var read = write; read < objects.length; read++) {
      final object = objects[read];
      if (nextDead < dead.length && read == dead[nextDead]) {
        _indexes.remove(object);
        nextDead++;
      } else {
        objects[write] = object;
        _indexes[object] = write++;
      }
    }
    objects.length = write;
  }

  /// Replaces this generation's contents and rebuilds the identity index.
  ///
  /// Bulk transitions use this instead of repeated [remove] and [add] calls so
  /// the list and index stay in sync without carrying stale positions across a
  /// collection cycle.
  void replaceAll(Iterable<GCObject> next) {
    clear();
    for (final obj in next) {
      add(obj);
    }
  }
}

Map _rawGcTableMap(Value table) => rawLuaSlot(table) as Map;

/// Implementation of a generational garbage collector as described in Lua 5.4 reference manual.
///
/// The generational garbage collector divides objects into two generations:
/// - Young generation (nursery): Contains newly created objects
/// - Old generation: Contains objects that have survived at least one collection cycle
///
/// The collector performs two types of collections:
/// - Minor collections: Only traverse objects in the young generation
/// - Major collections: Traverse all objects in both generations
///
/// This implementation follows section 2.5.2 of the Lua 5.4 reference manual:
/// "In generational mode, the collector does frequent minor collections, which traverses
/// only objects recently created. If after a minor collection the use of memory is still
/// above a limit, the collector does a stop-the-world major collection, which traverses
/// all objects."
class GenerationalGCManager {
  /// Reference to the runtime for accessing global state.
  // ignore: unused_field
  LuaRuntime _runtime;

  static int totalRegistrations = 0;
  static bool enableRegistrationHistogram = false;
  static final Map<Type, int> allocationHistogram = <Type, int>{};

  GenerationalGCManager(
    this._runtime, {
    this.policy = LuaGcPolicy.luaCompatible,
  }) {
    if (isHostManaged) {
      _isStopped = true;
      autoTriggerEnabled = false;
    }
  }

  /// The immutable memory-management policy selected for this runtime.
  final LuaGcPolicy policy;

  /// Whether Dart owns reclamation and Lua collector operations are no-ops.
  bool get isHostManaged => policy == LuaGcPolicy.hostManaged;

  void bindRuntime(LuaRuntime runtime) {
    _runtime = runtime;
  }

  void _trackYoung(GCObject obj) {
    youngGen.add(obj);
    obj.gcSpace = GCGenerationSpace.young;
  }

  void _trackOld(GCObject obj) {
    oldGen.add(obj);
    obj.gcSpace = GCGenerationSpace.old;
  }

  void _reclaimIncrementalObject(GCObject obj) {
    // Credit release clears gcSpace, so unlink from the generation first.
    switch (obj.gcSpace) {
      case GCGenerationSpace.young:
        youngGen.remove(obj);
      case GCGenerationSpace.old:
        oldGen.remove(obj);
      case null:
        break;
    }
    MemoryCredits.instance.onFree(obj);
    obj.gcSpace = null;
    obj.free();
  }

  /// Whether garbage collection is currently stopped.
  bool _isStopped = false;

  /// Returns whether garbage collection is currently stopped.
  bool get isStopped => _isStopped;

  /// Whether garbage collection is currently in progress (prevents recursive GC)
  bool _isCollecting = false;

  /// Tracks whether an automatic GC trigger has been requested.
  bool _autoTriggerRequested = false;

  /// Temporarily suppress auto-GC triggers during critical allocations.
  /// Used to prevent transient objects from being freed before collectgarbage("count").
  bool _suppressAutoTrigger = false;

  /// Whether automatic GC triggering is enabled for this manager.
  /// When disabled, allocation debt will accumulate but no auto work runs
  /// at safe points until re-enabled. Manual steps still work.
  bool autoTriggerEnabled = true;

  /// GC tuning parameters as described in Lua 5.4 reference manual.

  /// Controls the size of each incremental step.
  /// In Lua, this is logarithmic: a value of n means allocating 2^n bytes between steps.
  /// Default to Lua-like small step size; callers can adjust via tuning APIs.
  int stepSize = 1;

  /// Controls the frequency of minor collections.
  /// For a minor multiplier x, a new minor collection will be done when memory
  /// grows x% larger than the memory in use after the previous major collection.
  /// Default in Lua is 20, maximum is 200.
  int minorMultiplier = 100;

  /// Controls the frequency of major collections.
  /// For a major multiplier x, a new major collection will be done when memory
  /// grows x% larger than the memory in use after the previous major collection.
  /// Default in Lua is 100, maximum is 1000.
  int majorMultiplier = 100;

  /// Memory tracking for determining when to trigger collections.
  int _lastMinorBytes = 0;
  int _lastMajorBytes = 0;

  /// Whether the current collection cycle is complete.
  // ignore: prefer_final_fields
  bool _cycleComplete = true;

  /// Incremental GC state tracking
  GCPhase _currentPhase = GCPhase.idle;
  List<GCObject> _objectsToMark = [];
  // Use identity-based hashing for the marking queue: we only need to
  // check whether a specific object has been enqueued, which is an
  // identity comparison.  Value.hashCode (Lua-aware) is expensive and
  // unnecessary here (see doc/decisions.md).
  final Set<GCObject> _queuedToMark = HashSet<GCObject>.identity();
  final _dirtyFrameRoots = <Iterable<Object?> Function()>{};
  int _markingIndex = 0;
  List<GCObject> _objectsToSweep = [];
  int _sweepingIndex = 0;
  int _simulatedAllocationDebt = 0;

  /// Public getter for allocation debt (used by interpreter to trigger GC at safe points)
  int get allocationDebt => _simulatedAllocationDebt;

  /// Expose current GC phase for observation-sensitive behaviors (e.g.,
  /// iteration over weak-keys tables during finalization should still see
  /// dead keys until weak-key removals are applied after finalizers).
  GCPhase get currentPhase => _currentPhase;
  bool get isFinalizing => _currentPhase == GCPhase.finalizing;
  bool get isCycleActive => _currentPhase != GCPhase.idle;
  bool get isFinalizerActive => _finalizerActive;

  bool get hasPendingFinalizers => _toBeFinalized.isNotEmpty;
  bool get hasPendingAsyncFinalizers => _pendingAsyncFinalizers.isNotEmpty;
  bool get needsAsyncFinalizerDrain =>
      _currentPhase == GCPhase.finalizing ||
      hasPendingFinalizers ||
      hasPendingAsyncFinalizers;
  bool get isManualCollectRunning => _manualCollectRunning;

  /// Whether the tracked heap still contains an object that could require
  /// `__gc`-driven progress.
  ///
  /// Sparse loop rescue paths use this to avoid running major collections for
  /// hot numeric loops that have no finalizers to unblock.
  bool get hasTrackedFinalizerCandidates {
    if (isHostManaged) {
      return false;
    }
    bool isFinalizerCandidate(Object? object) {
      if (object is! Value || !object.finalizerEligible) {
        return false;
      }
      try {
        return !object.metatableOwnerHasWeakValues;
      } catch (_) {
        // Candidate scanning must never perturb runtime execution. If the
        // weak-owner check cannot inspect an unusual table shape, keep the
        // object eligible so finalizer-sensitive loops still make progress.
        return true;
      }
    }

    bool containsFinalizerCandidate(Iterable<Object?> objects) {
      for (final object in objects) {
        if (isFinalizerCandidate(object)) {
          return true;
        }
      }
      return false;
    }

    return hasPendingFinalizers ||
        hasPendingAsyncFinalizers ||
        containsFinalizerCandidate(youngGen.objects) ||
        containsFinalizerCandidate(oldGen.objects);
  }

  /// Long-lived allocation loops can keep debt above zero forever, which means
  /// a finalizer-sensitive loop may never reach the async finalization path.
  bool shouldForceAsyncLoopRescue(int loopCounter, int debt, int threshold) {
    if (loopCounter < 65536 || loopCounter % 65536 != 0) {
      return false;
    }
    if (!hasTrackedFinalizerCandidates) {
      return false;
    }
    return debt >= threshold || isCycleActive;
  }

  /// Whether an active incremental cycle should receive loop-backedge work.
  ///
  /// Finalizer-heavy loops need steady progress through marking/sweeping, but
  /// ordinary loops should not pay a collector step on every iteration.
  bool shouldAdvanceIncrementalLoopCycle(int loopCounter) {
    if (!isCycleActive && !hasPendingFinalizers && !hasPendingAsyncFinalizers) {
      return false;
    }
    final interval = switch (_currentPhase) {
      GCPhase.idle when hasPendingFinalizers || hasPendingAsyncFinalizers => 64,
      GCPhase.idle => 0,
      GCPhase.marking => 64,
      GCPhase.sweeping => 8,
      GCPhase.finalizing => 4,
    };
    return interval > 0 && loopCounter % interval == 0;
  }

  /// Finalization work drains the whole pending list in one step, so it can
  /// use a modestly larger budget. Marking and sweeping stay smaller to avoid
  /// slowing allocation-heavy loops that do not rely on finalizer latency.
  int loopIncrementalGcBudget() {
    return switch (_currentPhase) {
      GCPhase.idle when hasPendingFinalizers || hasPendingAsyncFinalizers => 32,
      GCPhase.idle => 0,
      GCPhase.marking => 16,
      GCPhase.sweeping => 128,
      GCPhase.finalizing => 32,
    };
  }

  bool tryEnterManualCollect() {
    if (_manualCollectRunning) {
      return false;
    }
    _manualCollectRunning = true;
    return true;
  }

  void exitManualCollect() {
    _manualCollectRunning = false;
  }

  DateTime? _lastManualCollectTimestamp;
  int _registrationsAtLastManualCollect = 0;
  int _manualCollectCooldown = 0;

  void noteManualCollectCompletion() {
    _lastManualCollectTimestamp = DateTime.now();
    _registrationsAtLastManualCollect = totalRegistrations;
    _manualCollectCooldown = 32;
  }

  void noteManualCollectSkip() {
    _lastManualCollectTimestamp = DateTime.now();
  }

  bool shouldThrottleManualCollect({
    Duration threshold = const Duration(milliseconds: 50),
    int maxNewRegistrations = 4096,
  }) {
    final newRegistrations =
        totalRegistrations - _registrationsAtLastManualCollect;

    if (_manualCollectCooldown > 0 &&
        newRegistrations < maxNewRegistrations &&
        !hasPendingFinalizers) {
      _manualCollectCooldown--;
      return true;
    }
    if (_lastManualCollectTimestamp == null) {
      return false;
    }
    final elapsed = DateTime.now().difference(_lastManualCollectTimestamp!);
    if (elapsed < threshold &&
        newRegistrations < maxNewRegistrations &&
        !hasPendingFinalizers) {
      return true;
    }
    return false;
  }

  /// The young generation (nursery) containing newly created objects.
  final Generation youngGen = Generation();

  /// The old generation containing objects that have survived at least one collection.
  final Generation oldGen = Generation();

  /// Remembered set for write barriers: old-gen objects that may contain
  /// references to young-gen objects. Scanned during minor collections.
  final Set<GCObject> _rememberedSet = HashSet<GCObject>.identity();

  // New fields for finalization logic
  final Set<GCObject> _toBeFinalized = HashSet<GCObject>.identity();
  final Set<GCObject> _alreadyFinalized = HashSet<GCObject>.identity();

  // Weak table tracking for major collections (package-private for testing)
  final List<Value> weakValuesTables = [];
  final List<Value> ephemeronTables = [];
  final List<Value> allWeakTables = [];

  /// Pending removals for weak-key/all-weak tables that must wait until after
  /// finalizers run (Lua expects weak keys to survive during finalization).
  final Map<Value, Set<dynamic>> _pendingWeakKeyRemovals =
      HashMap<Value, Set<dynamic>>.identity();
  // Removed: _pendingAllWeakRemovals (unused)
  final List<Future<void>> _pendingAsyncFinalizers = <Future<void>>[];

  /// Record a write barrier: [oldObj] (old generation) now references
  /// a young-generation object. The [oldObj] is added to the remembered
  /// set so it will be scanned during the next minor collection.
  void recordWriteBarrier(GCObject oldObj) {
    if (isHostManaged) {
      return;
    }
    _rememberedSet.add(oldObj);
  }

  /// Multiplicative factor applied to the allocation debt threshold before
  /// automatic collection is requested. This prevents small, frequent
  /// allocations (like loop scopes) from triggering GC every safe point.
  // Lower multiplier so auto-GC engages promptly in tight loops (e.g. gc.lua GC1)
  static const int _autoTriggerDebtMultiplier = 8;

  int _autoTriggerDebtThreshold() {
    return _allocationDebtThreshold() * _autoTriggerDebtMultiplier;
  }

  int get autoTriggerDebtThreshold => _autoTriggerDebtThreshold();

  /// Whether we're currently in a major collection (affects weak table handling)
  bool _inMajorCollection = false;
  Set<GCObject>? _weakScanRoots;
  bool _finalizerActive = false;
  bool _manualCollectRunning = false;

  /// Stops the garbage collector.
  ///
  /// This is equivalent to the Lua collectgarbage("stop") function.
  void stop() {
    _isStopped = true;
    Logger.debugLazy(() => 'GC stopped', category: 'GC');
  }

  /// Temporarily suppresses auto-GC triggers (for critical allocations).
  void suppressAutoTrigger() {
    _suppressAutoTrigger = true;
  }

  /// Re-enables auto-GC triggers after suppression.
  void resumeAutoTrigger() {
    _suppressAutoTrigger = false;
  }

  /// Starts the garbage collector.
  ///
  /// This is equivalent to the Lua collectgarbage("restart") function.
  void start() {
    if (isHostManaged) {
      return;
    }
    _isStopped = false;
    Logger.debugLazy(() => 'GC started', category: 'GC');
  }

  /// Returns whether the current collection cycle is complete.
  bool isCollectionCycleComplete() => _cycleComplete;

  /// Simulates memory allocation to potentially trigger garbage collection.
  ///
  /// This is used to trigger collection based on allocation pressure,
  /// similar to how Lua triggers collection when memory usage increases.
  void simulateAllocation(int bytes) {
    if (isHostManaged) return;
    if (_isStopped || bytes <= 0 || !autoTriggerEnabled) return;

    _simulatedAllocationDebt += bytes;
    Logger.debugLazy(
      () =>
          'Simulated allocation: bytes=$bytes, '
          'debt=$_simulatedAllocationDebt',
      category: 'GC',
    );

    _requestAutoTrigger();
  }

  /// Trigger GC if there's accumulated allocation debt.
  /// This should be called at safe points during execution.
  void triggerGCIfNeeded() {
    if (_simulatedAllocationDebt > 0 && !_isStopped && autoTriggerEnabled) {
      Logger.debugLazy(
        () =>
            'Manual triggerGCIfNeeded invoked with '
            'debt=$_simulatedAllocationDebt phase=$_currentPhase',
        category: 'GC',
      );
      _autoTriggerRequested = true;
      runPendingAutoTrigger();
    }
  }

  /// Perform an incremental garbage collection step.
  /// Returns true if the collection cycle is complete, false otherwise.
  bool performIncrementalStep(int stepSize) {
    if (isHostManaged) {
      return false;
    }
    // Note: Even when GC is stopped, manual steps should still work
    // Being "stopped" only means automatic collection is disabled

    final normalizedStepSize = math.max(1, stepSize);
    var remainingBudget = normalizedStepSize;
    var cycleComplete = false;

    Logger.debugLazy(
      () =>
          'Incremental GC step start: phase=$_currentPhase, '
          'stepSize=$normalizedStepSize, budget=$remainingBudget',
      category: 'GC',
    );

    while (remainingBudget > 0 && !cycleComplete) {
      switch (_currentPhase) {
        case GCPhase.idle:
          // Start a new collection cycle and re-evaluate with same budget.
          _startIncrementalCollection();
          continue;

        case GCPhase.marking:
          final workDone = _performMarkingWork(
            normalizedStepSize,
            remainingBudget,
          );
          remainingBudget -= workDone;
          break;

        case GCPhase.sweeping:
          final workDone = _performSweepingWork(
            normalizedStepSize,
            remainingBudget,
          );
          remainingBudget -= workDone;
          break;

        case GCPhase.finalizing:
          final workDone = _performFinalizingWork();
          remainingBudget -= workDone;
          cycleComplete = true;
          break;
      }
    }

    Logger.debugLazy(
      () =>
          'Incremental GC step end: phase=$_currentPhase, '
          'budgetRemaining=$remainingBudget, cycleComplete=$cycleComplete',
      category: 'GC',
    );

    return cycleComplete;
  }

  /// Performs one bounded manual collection slice of approximately [sizeKb].
  ///
  /// The return value is `true` only when this slice completes a collection
  /// cycle. Automatic collection may be stopped while manual steps continue to
  /// work, matching `collectgarbage("step", size)` behavior.
  bool performManualStep(int sizeKb) {
    final requestedKb = math.max(1, sizeKb);
    // One API call performs one bounded slice. Retrying internally can finish
    // the whole cycle regardless of size, which erases Lua's step-size pacing.
    const workScale = 16;
    final workUnits = math.min(requestedKb * workScale, 1 << 20);
    final cycleComplete = performIncrementalStep(workUnits);

    if (_simulatedAllocationDebt > 0) {
      final reductionBytes = requestedKb * 1024;
      _simulatedAllocationDebt = math.max(
        0,
        _simulatedAllocationDebt - reductionBytes,
      );
      if (_simulatedAllocationDebt == 0) {
        _autoTriggerRequested = false;
      }
    }

    return cycleComplete;
  }

  // Removed: _estimateManualStepTarget (unused)

  void _processSimulatedAllocationDebt({int iterationBudget = 1024}) {
    if (_isStopped || _isCollecting) {
      return;
    }

    final threshold = _allocationDebtThreshold();
    if (threshold <= 0) {
      return;
    }

    _isCollecting = true;
    try {
      var iterations = 0;
      while (true) {
        if (_currentPhase != GCPhase.idle) {
          _simulatedAllocationDebt = math.max(
            _simulatedAllocationDebt,
            threshold,
          );
        }

        if (_simulatedAllocationDebt < threshold) {
          break;
        }

        iterations++;
        final debtKb = math.max(1, (_simulatedAllocationDebt + 1023) ~/ 1024);
        final requested = math.max(stepSize, debtKb);
        final stepBudget = requested.clamp(1, 1 << 20).toInt();
        final cycleComplete = performIncrementalStep(stepBudget);

        if (cycleComplete) {
          _simulatedAllocationDebt = 0;
          break;
        }

        _simulatedAllocationDebt -= threshold;
        if (_simulatedAllocationDebt < 0) {
          _simulatedAllocationDebt = 0;
        }

        if (_currentPhase == GCPhase.idle || iterations >= iterationBudget) {
          break;
        }
      }
    } finally {
      _isCollecting = false;
    }
  }

  int _allocationDebtThreshold() {
    final normalizedStep = math.max(1, stepSize);
    return normalizedStep * 1024;
  }

  void _resetMarkingQueue() {
    _objectsToMark = [];
    _queuedToMark.clear();
    _markingIndex = 0;
  }

  bool _hasPendingMarkingWork() => _markingIndex < _objectsToMark.length;

  void _enqueueForMarking(GCObject obj) {
    if (_queuedToMark.add(obj)) {
      _objectsToMark.add(obj);
    }
  }

  void _markReachableForActiveCycle(GCObject root) {
    final pending = Queue<GCObject>()..add(root);

    while (pending.isNotEmpty) {
      final obj = pending.removeLast();
      if (obj is Value && obj.isFreed) {
        obj.revive();
      }
      ensureTracked(obj);
      if (obj.marked) {
        continue;
      }

      obj.marked = true;

      _visitIncrementalReferences(obj, (ref) {
        if (ref is! GCObject) {
          return;
        }
        if (ref is Value && ref.isFreed) {
          ref.revive();
        }
        ensureTracked(ref);
        if (!ref.marked) {
          pending.add(ref);
        }
      });
    }
  }

  /// Incremental write barrier for newly created references.
  ///
  /// During the marking phase, a reachable object can gain a reference to a
  /// fresh GC object after the parent was already marked. Without enqueueing
  /// that child here, the current collection cycle can sweep the new object
  /// even though it is already live through the mutated parent.
  void noteReferenceWrite(GCObject owner, Object? child) {
    if (isHostManaged) {
      return;
    }
    if (_currentPhase == GCPhase.idle || !owner.marked) {
      return;
    }

    if (child is! GCObject || child.marked) {
      return;
    }

    Logger.debugLazy(
      () =>
          'Incremental write barrier: ${owner.runtimeType} '
          '${owner.hashCode} -> ${child.runtimeType} ${child.hashCode}',
      category: 'GC',
    );
    if (_currentPhase == GCPhase.marking) {
      _enqueueForMarking(child);
      return;
    }

    Logger.debugLazy(
      () =>
          'Late-cycle write barrier: ${owner.runtimeType} '
          '${owner.hashCode} -> ${child.runtimeType} ${child.hashCode} '
          '(phase=$_currentPhase)',
      category: 'GC',
    );
    _markReachableForActiveCycle(child);
  }

  /// Notifies the incremental collector that a runtime root variable changed.
  ///
  /// Unlike [noteReferenceWrite], this is for ambient roots such as the
  /// interpreter's current environment/current function/current coroutine,
  /// which are not stored through a GCObject field setter.
  void noteRootWrite(Object? root) {
    if (isHostManaged) {
      return;
    }
    if (_currentPhase == GCPhase.idle || root is! GCObject || root.marked) {
      return;
    }

    Logger.debugLazy(
      () =>
          'Incremental root update: ${root.runtimeType} ${root.hashCode} '
          '(phase=$_currentPhase)',
      category: 'GC',
    );

    if (_currentPhase == GCPhase.marking) {
      _enqueueForMarking(root);
      return;
    }

    _markReachableForActiveCycle(root);
  }

  GCObject _dequeueForMarking() {
    final obj = _objectsToMark[_markingIndex++];
    _queuedToMark.remove(obj);
    if (_markingIndex >= _objectsToMark.length) {
      _resetMarkingQueue();
    }
    return obj;
  }

  void _startIncrementalCollection() {
    Logger.debugLazy(
      () => 'Starting incremental collection cycle',
      category: 'GC',
    );
    _cycleComplete = false;
    _currentPhase = GCPhase.marking;

    // Clear all marks first
    for (final obj in youngGen.objects) {
      obj.marked = false;
    }
    for (final obj in oldGen.objects) {
      obj.marked = false;
    }

    // Prepare objects to mark (start with roots)
    _resetMarkingQueue();
    _objectsToSweep = [];
    _sweepingIndex = 0;
    weakValuesTables.clear();
    ephemeronTables.clear();
    allWeakTables.clear();
    _pendingWeakKeyRemovals.clear();

    // Add root objects to marking queue
    final roots = buildRootSet(_runtime);
    for (final root in roots) {
      if (root is GCObject) {
        _enqueueForMarking(root);
      }
    }

    Logger.debugLazy(
      () =>
          'Initialized marking queue with ${_objectsToMark.length} '
          'root objects',
      category: 'GC',
    );

    // If no roots to mark, skip to sweeping
    if (!_hasPendingMarkingWork()) {
      Logger.debugLazy(
        () => 'No roots to mark, moving directly to sweeping',
        category: 'GC',
      );
      _currentPhase = GCPhase.sweeping;
      _objectsToSweep = [...youngGen.objects, ...oldGen.objects];
      _sweepingIndex = 0;
    }
  }

  /// A temporary can be overwritten before marking finishes. Remember its
  /// frame so the atomic marking pass traces the slots that are still live.
  void noteFrameRootWrite(
    Object? value,
    Iterable<Object?> Function() frameRoots,
  ) {
    if (value is! GCObject || value.marked) return;
    if (_currentPhase == GCPhase.marking) {
      _dirtyFrameRoots.add(frameRoots);
    } else {
      noteRootWrite(value);
    }
  }

  void _finishMarkingIfReady() {
    if (_hasPendingMarkingWork()) return;
    for (final frameRoots in _dirtyFrameRoots) {
      for (final root in frameRoots()) {
        if (root is GCObject && !root.marked) _enqueueForMarking(root);
      }
    }
    _dirtyFrameRoots.clear();
    if (_hasPendingMarkingWork()) return;

    // A later register read during sweeping would otherwise revive a value
    // whose last strong reference disappeared during marking.
    if (weakValuesTables.isNotEmpty || allWeakTables.isNotEmpty) {
      _convergeEphemerons();
      _clearWeakValues(retainTables: true);
      _clearAllWeak(valuesOnly: true);
    }
    _currentPhase = GCPhase.sweeping;
    _objectsToSweep = [...youngGen.objects, ...oldGen.objects];
    _sweepingIndex = 0;
  }

  int _performMarkingWork(int stepSize, int budget) {
    Logger.debugLazy(
      () =>
          'Incremental marking work (${_objectsToMark.length} objects in '
          'queue, pending=${_objectsToMark.length - _markingIndex}, budget=$budget)',
      category: 'GC',
    );

    var workDone = 0;
    final maxWorkPerStep = math.min(budget, _markingWorkQuota(stepSize));

    while (_hasPendingMarkingWork() && workDone < maxWorkPerStep) {
      final obj = _dequeueForMarking();

      if (!obj.marked) {
        obj.marked = true;
        Logger.debugLazy(
          () => 'Marked: ${obj.runtimeType} ${obj.hashCode}',
          category: 'GC',
        );

        _enqueueIncrementalReferences(obj);
      }

      workDone++;
    }

    Logger.debugLazy(
      () =>
          'Marking work complete: processed=$workDone, '
          'remaining=${_objectsToMark.length - _markingIndex}',
      category: 'GC',
    );

    _finishMarkingIfReady();
    return workDone;
  }

  int _performSweepingWork(int stepSize, int budget) {
    final remainingObjects = _objectsToSweep.length - _sweepingIndex;
    Logger.debugLazy(
      () =>
          'Incremental sweeping work ($remainingObjects objects '
          'remaining, budget=$budget)',
      category: 'GC',
    );

    if (_sweepingIndex >= _objectsToSweep.length) {
      _currentPhase = GCPhase.finalizing;
      return 0;
    }

    var workDone = 0;
    final maxWorkPerStep = math.min(budget, _sweepingWorkQuota(stepSize));
    final objectsToFree = <GCObject>[];

    while (_sweepingIndex < _objectsToSweep.length &&
        workDone < maxWorkPerStep) {
      final obj = _objectsToSweep[_sweepingIndex];

      if (!obj.marked) {
        if (obj is Value &&
            obj.hasMetamethod('__gc') &&
            !obj.metatableOwnerHasWeakValues &&
            !_alreadyFinalized.contains(obj)) {
          Logger.debugLazy(
            () =>
                'Queued for finalization: ${obj.runtimeType} '
                '${obj.hashCode}',
            category: 'GC',
          );
          _toBeFinalized.add(obj);
        } else {
          objectsToFree.add(obj);
          Logger.debugLazy(
            () => 'Marked for freeing: ${obj.runtimeType} ${obj.hashCode}',
            category: 'GC',
          );
        }
      }

      _sweepingIndex++;
      workDone++;
    }

    Logger.debugLazy(
      () =>
          'Sweeping work complete: processed=$workDone, '
          'toFree=${objectsToFree.length}, '
          'remaining=${_objectsToSweep.length - _sweepingIndex}',
      category: 'GC',
    );

    for (final obj in objectsToFree) {
      _reclaimIncrementalObject(obj);
    }

    if (_sweepingIndex >= _objectsToSweep.length) {
      Logger.debugLazy(
        () => 'Sweeping phase complete, moving to finalizing',
        category: 'GC',
      );
      _currentPhase = GCPhase.finalizing;
    }

    return workDone;
  }

  int _markingWorkQuota(int stepSize) {
    return _scaledWorkUnits(stepSize);
  }

  int _sweepingWorkQuota(int stepSize) {
    return _scaledWorkUnits(stepSize);
  }

  int _scaledWorkUnits(int stepSize) {
    final normalized = math.max(1, stepSize);
    return normalized;
  }

  // Removed: _totalWorkBudget (unused)

  int _performFinalizingWork() {
    Logger.debugLazy(() => 'Incremental finalizing work', category: 'GC');

    // Weak tables discovered during incremental marking still need the same
    // cleanup phase a full major collection performs. Without this, the
    // default incremental collector never clears kv/v/k entries under normal
    // allocation pressure, which shows up in closure.lua's weak-table loop.
    _convergeEphemerons();
    _clearWeakValues();
    _clearWeakKeys();
    _clearAllWeak();

    if (_toBeFinalized.isNotEmpty) {
      _finalizerActive = true;
      try {
        final pending = List<GCObject>.from(_toBeFinalized);
        _toBeFinalized.clear();

        for (final obj in pending) {
          var finalized = false;
          if (obj is Value &&
              obj.finalizerEligible &&
              obj.hasMetamethod('__gc')) {
            // Prefer the canonical wrapper for the object's metatable map,
            // falling back to the stored metatableRef when needed.
            Value? metaOwner = obj.metatableRef;
            try {
              final ownerMap = obj.getMetatable();
              if (ownerMap != null) {
                final lookup = Value.lookupCanonicalTableWrapper(ownerMap);
                if (lookup != null) metaOwner = lookup;
              }
            } catch (_) {}
            final ownerWeakV = obj.metatableOwnerHasWeakValues;
            // Skip finalizer if meta-owner is weak-values
            if (!ownerWeakV) {
              // Also re-check metamethod presence under current semantics
              if (!obj.hasMetamethod('__gc')) {
                continue;
              }
              _alreadyFinalized.add(obj);
              try {
                final result = obj.callMetamethod('__gc', [obj]);
                if (result is Future) {
                  _pendingAsyncFinalizers.add(
                    result.then<void>((_) {}).catchError((error, stack) {
                      Logger.debugLazy(
                        () => 'Async finalizer error: $error',
                        category: 'GC',
                      );
                    }),
                  );
                }
                finalized = true;
              } catch (error) {
                Logger.debugLazy(
                  () => 'Error in finalizer: $error',
                  category: 'GC',
                );
              }
            } else {
              if (Logger.enabled) {
                Logger.debugLazy(
                  () =>
                      'Skip __gc (incremental) due to weak-values meta-owner: obj=${obj.hashCode} owner=${(metaOwner as Value).hashCode}',
                  category: 'GC',
                );
              }
            }
          }

          // Free object now in incremental mode
          _reclaimIncrementalObject(obj);
          if (finalized) _alreadyFinalized.remove(obj);
        }
      } finally {
        _finalizerActive = false;
      }
    }

    // Update memory tracking
    _lastMinorBytes = estimateMemoryUse();
    _lastMajorBytes = estimateMemoryUse();
    _simulatedAllocationDebt = 0;

    // Clean up state
    _applyPendingWeakRemovals();
    _resetMarkingQueue();
    _objectsToSweep.clear();
    _sweepingIndex = 0;
    weakValuesTables.clear();
    ephemeronTables.clear();
    allWeakTables.clear();

    // Complete the cycle
    _cycleComplete = true;
    _dirtyFrameRoots.clear();
    _currentPhase = GCPhase.idle;

    Logger.debugLazy(
      () => 'Incremental collection cycle complete',
      category: 'GC',
    );
    return 1;
  }

  void _visitIncrementalReferences(GCObject obj, void Function(Object?) visit) {
    if (obj is! Value || !obj.isTable) {
      for (final reference in obj.getReferences()) {
        visit(reference);
      }
      return;
    }

    final mode = obj.tableWeakMode;
    switch (mode) {
      case 'k':
        if (!ephemeronTables.contains(obj)) ephemeronTables.add(obj);
      case 'v':
        if (!weakValuesTables.contains(obj)) weakValuesTables.add(obj);
      case 'kv':
        if (!allWeakTables.contains(obj)) allWeakTables.add(obj);
    }

    if (mode != 'k' && mode != 'kv') {
      final table = obj.raw as Map;
      final strongValues = mode != 'v';
      if (table is TableStorage) {
        table.visitStrongEntries(
          referencesOnly: true,
          strongKeys: true,
          strongValues: strongValues,
          visit: visit,
        );
      } else {
        for (final key in table.keys) {
          visit(key);
        }
        if (strongValues) {
          for (final value in table.values) {
            visit(value);
          }
        }
      }
    }
    if (obj.metatable case final metatable?) visit(metatable);
    if (obj.upvalues case final upvalues?) {
      for (final upvalue in upvalues) {
        visit(upvalue);
      }
    }
  }

  void _enqueueIncrementalReferences(GCObject obj) {
    _visitIncrementalReferences(obj, _enqueueUnmarkedReference);
  }

  void _enqueueUnmarkedReference(Object? reference) {
    if (reference is GCObject && !reference.marked) {
      _enqueueForMarking(reference);
    }
  }

  /// Adds [obj] to its current generation if it was created unregistered.
  ///
  /// Late registration uses the same Lua-visible memory classification as
  /// normal allocation. This is important for transient scalar wrappers:
  /// tracking them for reachability must not make `collectgarbage("count")`
  /// report memory that allocation-time registration would have excluded.
  void ensureTracked(GCObject obj) {
    if (isHostManaged) {
      return;
    }
    if (obj.gcSpace != null) {
      return;
    }

    final shouldCount = obj is! Value || obj.shouldCountGcAllocation;

    if (obj.isOld) {
      _trackOld(obj);
      if (shouldCount) {
        MemoryCredits.instance.onAllocate(obj, space: GCGenerationSpace.old);
      } else {
        MemoryCredits.instance.onTrackExcluded(
          obj,
          space: GCGenerationSpace.old,
        );
      }
    } else {
      _trackYoung(obj);
      if (shouldCount) {
        MemoryCredits.instance.onAllocate(obj, space: GCGenerationSpace.young);
      } else {
        MemoryCredits.instance.onTrackExcluded(
          obj,
          space: GCGenerationSpace.young,
        );
      }
    }
    _considerTrackedObjectDuringMarking(obj);
  }

  bool _isTracked(GCObject obj) {
    return obj.gcSpace != null;
  }

  /// Registers a new object with the garbage collector.
  ///
  /// New objects are always placed in the young generation (nursery).
  void register(GCObject obj, {bool countAllocation = true}) {
    if (isHostManaged) {
      return;
    }
    // Prevent duplicate registrations - if object is already tracked, skip
    if (obj.gcSpace != null) {
      Logger.debugLazy(
        () =>
            'Skipping duplicate registration: '
            '${obj.runtimeType} ${obj.hashCode}',
        category: 'GC',
      );
      return;
    }

    if (countAllocation) {
      totalRegistrations++;
    }
    if (enableRegistrationHistogram) {
      final type = obj.runtimeType;
      final newCount = (allocationHistogram[type] ?? 0) + 1;
      allocationHistogram[type] = newCount;
      if (Logger.enabled && totalRegistrations % 5000 == 0) {
        final topEntries = allocationHistogram.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        final summary = topEntries
            .take(5)
            .map((entry) => '${entry.key}:${entry.value}')
            .join(', ');
        Logger.debugLazy(
          () =>
              'GC register stats: total=$totalRegistrations, '
              'debt=$_simulatedAllocationDebt, topTypes=[$summary]',
          category: 'GC',
        );
      }
    }
    _trackYoung(obj);
    if (countAllocation) {
      // Only count allocation in MemoryCredits if countAllocation is true
      // This excludes transient execution context objects (Environments, Boxes)
      // from collectgarbage("count") to match Lua's behavior
      final size = obj.estimatedSize;
      MemoryCredits.instance.onAllocate(
        obj,
        space: GCGenerationSpace.young,
        estimatedSize: size,
      );
      // Don't trigger GC immediately during registration - only accumulate debt
      // GC will run at safe points during execution
      _simulatedAllocationDebt += size;
      _requestAutoTrigger();
    } else {
      MemoryCredits.instance.onTrackExcluded(
        obj,
        space: GCGenerationSpace.young,
      );
    }
    if (obj is Value && obj.isTable) {
      Logger.debugLazy(
        () => 'Register table ${obj.hashCode} weakMode=${obj.tableWeakMode}',
        category: 'GC',
      );
    }
    Logger.debugLazy(
      () => 'Register: ${obj.runtimeType} ${obj.hashCode}',
      category: 'GC',
    );
    _considerTrackedObjectDuringMarking(obj);
  }

  void _considerTrackedObjectDuringMarking(GCObject obj) {
    if (!_isCollecting || _currentPhase != GCPhase.marking || obj.marked) {
      return;
    }
    _enqueueForMarking(obj);
  }

  void _requestAutoTrigger() {
    if (_isStopped || _suppressAutoTrigger || _simulatedAllocationDebt <= 0) {
      return;
    }
    final triggerThreshold = _autoTriggerDebtThreshold();
    if (_simulatedAllocationDebt >= triggerThreshold) {
      Logger.debugLazy(
        () =>
            'Auto trigger request check: debt=$_simulatedAllocationDebt '
            'threshold=$triggerThreshold requested=$_autoTriggerRequested',
        category: 'GC',
      );
      if (!_autoTriggerRequested && Logger.enabled) {
        Logger.debugLazy(
          () =>
              'Auto trigger requested: debt=$_simulatedAllocationDebt '
              'threshold=$triggerThreshold (stepSize=$stepSize, '
              'multiplier=$_autoTriggerDebtMultiplier)',
          category: 'GC',
        );
      }
      _autoTriggerRequested = true;
    }
  }

  /// Runs pending automatic garbage collection work if requested.
  ///
  /// This should only be called from interpreter-designated safe points.
  void runPendingAutoTrigger() {
    Logger.debugLazy(
      () =>
          'runPendingAutoTrigger start: stopped=$_isStopped '
          'enabled=$autoTriggerEnabled requested=$_autoTriggerRequested '
          'debt=$_simulatedAllocationDebt collecting=$_isCollecting '
          'phase=$_currentPhase',
      category: 'GC',
    );
    if (_isStopped ||
        !autoTriggerEnabled ||
        !_autoTriggerRequested ||
        _simulatedAllocationDebt <= 0) {
      Logger.debugLazy(() => 'runPendingAutoTrigger bail', category: 'GC');
      return;
    }

    if (_isCollecting) {
      Logger.debugLazy(
        () => 'runPendingAutoTrigger already collecting',
        category: 'GC',
      );
      return;
    }

    final debtBefore = _simulatedAllocationDebt;
    final phaseBefore = _currentPhase;
    final stopwatch = Stopwatch()..start();
    final iterationScale = math.max(
      1,
      debtBefore ~/ math.max(1, _autoTriggerDebtThreshold()),
    );
    final phaseMultiplier = _currentPhase == GCPhase.idle ? 1 : 2;
    final iterationBudget = math.min(
      256,
      math.max(16, iterationScale * 16 * phaseMultiplier),
    );

    _autoTriggerRequested = false;
    _processSimulatedAllocationDebt(iterationBudget: iterationBudget);

    final requeueThreshold = _autoTriggerDebtThreshold();
    if (!_isStopped && _simulatedAllocationDebt >= requeueThreshold) {
      // More debt remains; schedule another run at the next safe point.
      _autoTriggerRequested = true;
    }

    stopwatch.stop();
    if (Logger.enabled) {
      Logger.debugLazy(
        () =>
            'Auto GC safe point: phaseBefore=$phaseBefore, '
            'debtBefore=$debtBefore, debtAfter=$_simulatedAllocationDebt, '
            'iterationBudget=$iterationBudget, '
            'duration=${stopwatch.elapsedMilliseconds}ms',
        category: 'GC',
      );
    }
  }

  Future<void> drainPendingAsyncFinalizers() async {
    while (_pendingAsyncFinalizers.isNotEmpty) {
      final pending = List<Future<void>>.of(_pendingAsyncFinalizers);
      _pendingAsyncFinalizers.clear();
      await Future.wait(pending);
    }
  }

  /// Drains any in-progress incremental collection cycle by repeatedly
  /// performing incremental steps until the collector returns to the idle
  /// phase or a maximum iteration budget is reached. Returns `true` if the
  /// collector is idle afterwards.
  bool drainCurrentIncrementalCycle({
    int maxIterations = 4096,
    int stepSize = 256,
  }) {
    if (_currentPhase == GCPhase.idle) {
      return true;
    }
    final normalizedStep = math.max(1, stepSize);
    var iterations = 0;
    while (_currentPhase != GCPhase.idle && iterations < maxIterations) {
      final cycleComplete = performIncrementalStep(normalizedStep);
      iterations++;
      if (cycleComplete) {
        break;
      }
    }
    return _currentPhase == GCPhase.idle;
  }

  void abandonIncrementalCycleForMajorCollect() {
    if (_currentPhase == GCPhase.idle) {
      return;
    }
    _resetMarkingQueue();
    _objectsToSweep.clear();
    _sweepingIndex = 0;
    _toBeFinalized.clear();
    weakValuesTables.clear();
    ephemeronTables.clear();
    allWeakTables.clear();
    _pendingWeakKeyRemovals.clear();
    _dirtyFrameRoots.clear();
    _currentPhase = GCPhase.idle;
    _cycleComplete = true;
  }

  /// Promotes an object from the young generation to the old generation.
  ///
  /// This happens when an object survives a minor collection cycle,
  /// indicating it may have a longer lifetime.
  void promote(GCObject obj) {
    Logger.debugLazy(
      () => 'Promote: ${obj.runtimeType} ${obj.hashCode}',
      category: 'GC',
    );
    if (obj.gcSpace == GCGenerationSpace.young) {
      youngGen.remove(obj);
    }
    _trackOld(obj);
    obj.isOld = true;
    MemoryCredits.instance.onPromote(obj);
    Logger.debugLazy(() => 'Promoted object to old generation', category: 'GC');
  }

  /// Marks all live objects in a generation starting from the given roots.
  void _markRoots(List<Object?> roots) {
    for (final root in roots) {
      _discover(root);
    }
  }

  /// Builds the root set for garbage collection from interpreter state.
  /// This should include all objects that should be considered as roots:
  /// - Global environment and current stack frames
  /// - All live coroutines
  /// - VM singletons that hold GCObjects
  List<Object?> buildRootSet(LuaRuntime vm) {
    // Use the interpreter's existing getRoots method which includes:
    // - Current environment (globals)
    // - Call stack
    // - Evaluation stack
    // - Current coroutine and main thread
    // - Active coroutines set
    final roots = vm.getRoots();

    // Add evaluation stack contents explicitly so temporaries stay rooted
    if (vm.evalStack.items.isNotEmpty) {
      roots.addAll(vm.evalStack.items);
    }

    // Include environments referenced by call frames. Do not treat
    // `debugLocals` snapshots as GC roots: they are for debugging/UI and can
    // legitimately lag behind the live local state (for example after `k = nil`
    // and before the next debug sync), which would otherwise retain dead
    // values across explicit `collectgarbage()` calls.
    for (final frame in vm.callStack.frames) {
      if (frame.env != null) {
        roots.add(frame.env);
      }
      if (frame.callable != null) {
        // Call frames must root the callable itself, not just the environment.
        // Otherwise closures that are only reachable from an in-flight frame
        // can disappear during an explicit collectgarbage(), which shows up as
        // lost upvalues after load()/wrap()/reader-style helpers.
        roots.add(frame.callable!);
      }
    }

    // Seed locals from the current environment explicitly to ensure top-level
    // locals (e.g., in scripts) are discovered even if Box traversal happens
    // later in marking. This does not change reachability; it only ensures
    // locals are discovered early in the mark phase.
    try {
      final env = vm.getCurrentEnv();
      for (final entry in env.values.entries) {
        final box = entry.value;
        roots.add(box);
        final val = box.value;
        if (val is GCObject) {
          roots.add(val);
        }
      }
    } catch (_) {}

    Logger.debugLazy(
      () => 'Built root set with ${roots.length} roots',
      category: 'GC',
    );
    return roots;
  }

  /// Recursively discovers and marks live objects starting from a given object.
  ///
  /// This implements the mark phase of the mark-and-sweep algorithm,
  /// traversing the object graph to find all reachable objects.
  void _discover(Object? obj) {
    if (obj == null) {
      return;
    }

    Logger.debugLazy(
      () =>
          'Discover: ${obj.runtimeType} ${obj.hashCode} '
          '(inMajorCollection: $_inMajorCollection)',
      category: 'GC',
    );
    if (obj is Box) {
      Logger.debugLazy(
        () => 'Discover Box name=${obj.debugName} value=${obj.value}',
        category: 'GC',
      );
    }

    if (obj is GCObject) {
      // Only objects enrolled in this collector had their marks reset. A
      // premarked host or foreign object can hide an unvisited weak table.
      final scanRoots = _weakScanRoots;
      if (scanRoots != null && obj.marked) {
        final generation = obj.gcSpace;
        if (generation == null ||
            !(generation == GCGenerationSpace.young ? youngGen : oldGen)
                .contains(obj)) {
          scanRoots.add(obj);
        }
      }
      // Ensure discovered Value objects are tracked by this manager so they
      // participate in separation/promotion and appear in generations. This
      // restores previous behavior used by the Lua GC integration tests.
      if (obj is Value) {
        if (obj.isFreed) {
          obj.revive();
        }
        ensureTracked(obj);
      }

      if (obj.marked) {
        if (obj is Value && obj.isTable) {
          final weakMode = obj.tableWeakMode;
          if (weakMode != null && (_inMajorCollection || weakMode == 'kv')) {
            _handleTableTraversal(obj);
          }
        }
        return;
      }

      obj.marked = true;

      if (obj is Value && obj.isTable) {
        final weakMode = obj.tableWeakMode;
        if (weakMode != null && (_inMajorCollection || weakMode == 'kv')) {
          Logger.debugLazy(
            () => 'Mark table ${obj.hashCode} weakMode=$weakMode',
            category: 'GC',
          );
          _handleTableTraversal(obj);
          return;
        }
      }

      for (final ref in obj.getReferences()) {
        _discover(ref);
      }
      return;
    }

    if (obj is Map) {
      // If this Map belongs to a Value table, delegate discovery to the
      // owning Value wrapper so weak semantics (__mode) are honored. Also
      // make sure we actually discover the owner; otherwise we might skip
      // traversing this table entirely if only the raw Map is rooted.
      final owner = Value.lookupCanonicalTableWrapper(obj);
      if (owner != null) {
        _discover(owner);
        return;
      }

      // Skip empty maps and perform quick scan for GC-relevant entries
      if (obj.isEmpty) return;

      bool hasGCContent = false;
      for (final entry in obj.entries) {
        if (entry.key is GCObject || entry.value is GCObject) {
          hasGCContent = true;
          break;
        }
      }

      if (!hasGCContent) return;

      Logger.debugLazy(
        () =>
            'Map traversal (non-Value owner): ${obj.runtimeType} '
            '${obj.hashCode} with ${obj.length} entries',
        category: 'GC',
      );

      // Only traverse entries that could contain GCObjects
      obj.forEach((key, value) {
        if (key is GCObject || value is GCObject) {
          _discover(key);
          _discover(value);
        }
      });
      return;
    }

    if (obj is Iterable) {
      // Skip empty iterables and perform quick scan for GC-relevant content
      if (obj.isEmpty) return;

      bool hasGCContent = false;
      for (final item in obj) {
        if (item is GCObject) {
          hasGCContent = true;
          break;
        }
      }

      if (!hasGCContent) return;

      Logger.debugLazy(
        () =>
            'Iterable traversal: ${obj.runtimeType} ${obj.hashCode} '
            'with ${obj.length} items',
        category: 'GC',
      );
      for (final item in obj) {
        if (item is GCObject || item is Value) {
          _discover(item);
        }
      }
      return;
    }

    Logger.debugLazy(
      () => 'Ignoring non-GC object: ${obj.runtimeType} ${obj.hashCode}',
      category: 'GC',
    );
  }

  /// Handles traversal of table objects based on their weak mode.
  /// This is only used during major collections where weak semantics apply.
  void _handleTableTraversal(Value table) {
    assert(table.isTable);

    final weakMode = table.tableWeakMode;

    Logger.debugLazy(
      () =>
          'Handling table traversal for table ${table.hashCode}, weak '
          'mode: $weakMode',
      category: 'GC',
    );

    if (weakMode == null) {
      Logger.debugLazy(
        () =>
            'Table ${table.hashCode} has no weak mode '
            '(metatable: ${table.metatable})',
        category: 'GC',
      );
      // Strong table - traverse normally
      for (final ref in table.getReferencesForGC(
        strongKeys: true,
        strongValues: true,
      )) {
        _discover(ref);
      }
    } else if (weakMode == 'v') {
      // Weak values - traverse keys only, mark table for later clearing
      Logger.debugLazy(
        () =>
            'Table ${table.hashCode} has weak values, adding to '
            'tracking list',
        category: 'GC',
      );
      if (!weakValuesTables.contains(table)) {
        weakValuesTables.add(table);
      }
      for (final ref in table.getReferencesForGC(
        strongKeys: true,
        strongValues: false,
      )) {
        _discover(ref);
      }
    } else if (weakMode == 'k') {
      // Weak keys (ephemeron) - special handling needed
      Logger.debugLazy(
        () =>
            'Table ${table.hashCode} has weak keys, adding to '
            'ephemeron list',
        category: 'GC',
      );
      final isNewEphemeronTable = !ephemeronTables.contains(table);
      if (isNewEphemeronTable) {
        ephemeronTables.add(table);
      }

      if (_inMajorCollection && isNewEphemeronTable) {
        final tableMap = _rawGcTableMap(table);
        for (final entry in tableMap.entries) {
          final key = entry.key;
          if (key is Value) {
            final canonicalKey = _canonicalWeakKey(key);
            if (!canonicalKey.marked) {
              continue;
            }
            canonicalKey.marked = false;
            Logger.debugLazy(
              () =>
                  'Unmarking weak key ${canonicalKey.hashCode} for table '
                  '${table.hashCode}',
              category: 'GC',
            );
          }
        }
      }

      // For ephemeron tables, we don't traverse table entries initially.
      // Instead, we only traverse non-entry references (metatable, etc.)
      // The entries will be handled during ephemeron convergence.

      // Only traverse metatable and other non-entry references
      if (table.metatable != null) {
        _discover(table.metatable);
      }

      // Include upvalues if present (now GCObjects themselves)
      if (table.upvalues != null) {
        for (final upvalue in table.upvalues!) {
          _discover(upvalue);
        }
      }
    } else if (weakMode == 'kv') {
      // All weak - don't traverse entries at all
      Logger.debugLazy(
        () =>
            'Table ${table.hashCode} is all-weak, adding to '
            'all-weak list',
        category: 'GC',
      );
      if (!allWeakTables.contains(table)) {
        allWeakTables.add(table);
      }
      for (final ref in table.getReferencesForGC(
        strongKeys: false,
        strongValues: false,
      )) {
        _discover(ref);
      }
    }
  }

  /// Clears dead entries from weak-values tables.
  /// Called after marking phase during major collection.
  void _clearWeakValues({bool retainTables = false}) {
    Logger.debugLazy(
      () =>
          'Starting weak values clearing for ${weakValuesTables.length} '
          'tables',
      category: 'GC',
    );

    for (final table in weakValuesTables) {
      final tableMap = _rawGcTableMap(table);
      final entriesToRemove = <dynamic>[];

      Logger.debugLazy(
        () =>
            'Checking weak table ${table.hashCode} with ${tableMap.length} '
            'entries',
        category: 'GC',
      );

      for (final entry in tableMap.entries) {
        final key = entry.key;
        final value = entry.value;
        final keyMarked = (key is GCObject) ? key.marked : 'N/A';
        final valueMarked = (value is GCObject) ? value.marked : 'N/A';

        Logger.debugLazy(
          () =>
              'WeakValueCheck: table=${table.hashCode} '
              'keyType=${key.runtimeType} keyMarked=$keyMarked value=$value '
              'valueType=${value.runtimeType} valueMarked=$valueMarked '
              'isPrimitive=${value is Value ? value.isPrimitiveLike : false}',
          category: 'GC',
        );

        // If key and value are the same underlying object (common in a[t]=t),
        // the strong key keeps the object alive; do not clear such entries
        // even if the value wrapper itself is unmarked.
        bool sameObject = false;
        if (key is Value && value is Value) {
          sameObject =
              identical(key, value) ||
              identical(rawLuaSlot(key), rawLuaSlot(value));
        }

        if (!sameObject &&
            ((value is Value &&
                    !value.isPrimitiveLike &&
                    (!value.marked || value.isFreed)) ||
                (_isCollectableNonPrimitiveGC(value) &&
                    !(value as GCObject).marked))) {
          entriesToRemove.add(entry.key);
          Logger.debugLazy(
            () => 'Marking for removal: ${entry.key} -> $value',
            category: 'GC',
          );
        }
      }

      Logger.debugLazy(
        () =>
            'Removing ${entriesToRemove.length} entries from table '
            '${table.hashCode}',
        category: 'GC',
      );

      for (final key in entriesToRemove) {
        // Before removing the entry, preserve the key if it's a Value object
        // This ensures the key survives the collection cycle as per Lua semantics
        if (key is Value && !key.isPrimitiveLike) {
          final preservedKey = _canonicalWeakKey(key);
          // Re-mark the key to keep it alive during this collection
          preservedKey.marked = true;
          // Add the key back to the appropriate generation so it survives separation
          final preservedSpace = preservedKey.gcSpace;
          if (preservedSpace == GCGenerationSpace.young) {
            // Key is already in young generation, just keep it marked
          } else if (preservedSpace == GCGenerationSpace.old) {
            // Key is already in old generation, just keep it marked
          } else {
            // Key is not in any generation, add it to young generation
            _trackYoung(preservedKey);
            Logger.debugLazy(
              () =>
                  'Added preserved key ${preservedKey.hashCode} back to '
                  'young generation',
              category: 'GC',
            );
          }
          Logger.debugLazy(
            () =>
                'Preserving weak table key ${preservedKey.hashCode} when clearing '
                'weak value',
            category: 'GC',
          );
        }
        tableMap.remove(key);
      }
      for (final entry in tableMap.entries) {
        _preserveWeakSurvivor(entry.key);
        _preserveWeakSurvivor(entry.value);
      }
      // Recalculate credits after removing entries to update total tracked memory
      if (entriesToRemove.isNotEmpty) {
        _noteRawWeakTableMutation(table);
        MemoryCredits.instance.recalculate(table);
      }
    }
    if (!retainTables) weakValuesTables.clear();
  }

  /// Clears dead entries from all-weak tables.
  /// Called after marking phase during major collection.
  void _clearAllWeak({bool valuesOnly = false}) {
    for (final table in allWeakTables) {
      final tableMap = _rawGcTableMap(table);
      final keysToRemove = <dynamic>[];
      for (final entry in tableMap.entries) {
        final key = entry.key;
        final value = entry.value;

        // In all-weak tables, primitive-like keys/values (e.g., strings, numbers)
        // behave as immediate values and should not cause removal when only
        // reachable through the weak table. This matches Lua's behavior that
        // allows string->string survivors in kv tables.
        final keyDead =
            (key is Value && !key.isPrimitiveLike && !_isMarkedWeakKey(key)) ||
            (_isCollectableNonPrimitiveGC(key) && !(key as GCObject).marked);
        var valueDead =
            (value is Value &&
                !value.isPrimitiveLike &&
                (!value.marked || value.isFreed)) ||
            (_isCollectableNonPrimitiveGC(value) &&
                !(value as GCObject).marked);
        if (!valueDead && value is Value && !_isTracked(value)) {
          if (!value.isPrimitiveLike) {
            valueDead = true;
          }
        }

        if ((!valuesOnly && keyDead) || valueDead) {
          keysToRemove.add(entry.key);
        } else if (!valuesOnly) {
          // Entry survives. Primitive-like Value wrappers can exist only
          // through the weak table itself, so revive and re-track them here.
          _preserveWeakSurvivor(key);
          _preserveWeakSurvivor(value);
        }
      }
      for (final k in keysToRemove) {
        tableMap.remove(k);
      }
      // Invalidate cache and recalculate credits after removing entries.
      // Don't manually adjust the cache - let recalculate() rebuild it from scratch
      // to avoid double-decrement bugs.
      if (keysToRemove.isNotEmpty) {
        _noteRawWeakTableMutation(table);
        MemoryCredits.instance.recalculate(table);
      }
    }
    if (!valuesOnly) allWeakTables.clear();
  }

  /// Performs ephemeron convergence for weak keys tables.
  ///
  /// Ephemeron semantics: a value in a weak-keys table survives only if
  /// its key is strongly reachable from outside the ephemeron tables.
  /// This requires iterative convergence until a fixed point is reached.
  void _convergeEphemerons() {
    if (ephemeronTables.isEmpty) return;

    Logger.debugLazy(
      () =>
          'Starting ephemeron convergence for ${ephemeronTables.length} '
          'tables',
      category: 'GC',
    );

    bool changed = true;
    int iterations = 0;
    const maxIterations = 1000; // Safety limit to prevent infinite loops

    while (changed && iterations < maxIterations) {
      changed = false;
      iterations++;

      Logger.debugLazy(
        () => 'Ephemeron convergence iteration $iterations',
        category: 'GC',
      );

      for (final table in ephemeronTables) {
        final tableMap = _rawGcTableMap(table);

        for (final entry in tableMap.entries) {
          final key = entry.key;
          final value = entry.value;

          // If key is marked (strongly reachable) and value is not yet marked,
          // mark the value and propagate from it
          if (_isMarkedWeakKey(key)) {
            if (_isCollectableNonPrimitiveGC(value) &&
                !(value as GCObject).marked) {
              Logger.debugLazy(
                () =>
                    'Ephemeron: marking value ${value.hashCode} due to '
                    'marked key ${key.hashCode}',
                category: 'GC',
              );
              _discover(value);
              changed = true;
            } else if (value is Value && !value.marked) {
              Logger.debugLazy(
                () =>
                    'Ephemeron: marking value ${value.hashCode} due to '
                    'marked key ${key.hashCode}',
                category: 'GC',
              );
              _discover(value);
              changed = true;
            }
          }
        }
      }
    }

    Logger.debugLazy(
      () => 'Ephemeron convergence completed after $iterations iterations',
      category: 'GC',
    );

    if (iterations >= maxIterations) {
      Logger.debugLazy(
        () => 'Warning: Ephemeron convergence hit iteration limit',
        category: 'GC',
      );
    }
  }

  void _scheduleWeakKeyRemoval(Value table, dynamic key) {
    final pending = _pendingWeakKeyRemovals.putIfAbsent(
      table,
      () => HashSet<dynamic>.identity(),
    );
    pending.add(key);
  }

  // Removed: _scheduleAllWeakRemoval (unused)

  bool _isCollectableNonPrimitiveGC(Object? value) {
    return value is GCObject && value is! Value && value is! LuaString;
  }

  Value _canonicalWeakKey(Value key) {
    if (key.isPrimitiveLike) {
      return key;
    }
    final canonical = Value.lookupCanonicalTableWrapper(rawLuaSlot(key));
    return canonical ?? key;
  }

  bool _isMarkedWeakKey(Object? key) {
    return switch (key) {
      final Value value when !value.isPrimitiveLike => _canonicalWeakKey(
        value,
      ).marked,
      final Value value => value.marked,
      final GCObject object => object.marked,
      _ => false,
    };
  }

  bool _isTrackedWeakKey(Object? key) {
    return switch (key) {
      final Value value when !value.isPrimitiveLike => _isTracked(
        _canonicalWeakKey(value),
      ),
      final Value value => _isTracked(value),
      final GCObject object => _isTracked(object),
      _ => false,
    };
  }

  void _noteRawWeakTableMutation(Value table) {
    table.noteRawTableMutation();
  }

  void _applyPendingWeakRemovals() {
    void apply(Map<Value, Set<dynamic>> pending) {
      pending.forEach((table, keys) {
        final tableMap = _rawGcTableMap(table);
        for (final key in keys) {
          Logger.debugLazy(
            () =>
                'Applying pending removal for table ${table.hashCode} '
                'key=$key',
            category: 'GC',
          );
          tableMap.remove(key);
        }
        // Invalidate cache and recalculate credits after removing entries
        if (keys.isNotEmpty) {
          _noteRawWeakTableMutation(table);
          MemoryCredits.instance.recalculate(table);
        }
      });
      pending.clear();
    }

    apply(_pendingWeakKeyRemovals);
    // For all-weak tables, entries are cleared before finalizers.
  }

  /// Clean weak-values entries in metatables of objects scheduled for
  /// finalization before we re-mark them. This ensures metamethods whose only
  /// references are weak (e.g., __gc placed in a weak-values metatable) are
  /// removed prior to running finalizers, matching Lua's ordering.
  void _preFinalizerWeakValuesCleanup() {
    if (_toBeFinalized.isEmpty) return;
    for (final obj in _toBeFinalized) {
      if (obj is! Value) continue;
      final rawMetaOwner = Value.rawMetatableOwnerForTable(rawLuaSlot(obj));
      final metaTable = rawMetaOwner is Map ? rawMetaOwner : obj.getMetatable();
      if (metaTable == null) continue;
      final metaVal = obj.metatableRef;
      final canonicalOwner = switch (metaVal) {
        final Value value =>
          Value.lookupCanonicalTableWrapper(rawLuaSlot(value)) ?? value,
        _ => null,
      };
      final isWeakV = Value.tableObjectHasWeakValues(metaTable);
      if (Logger.enabled) {
        Logger.debugLazy(
          () =>
              'Pre-finalizer: obj=${obj.hashCode} meta=${canonicalOwner?.hashCode ?? 'raw'} mode=${Value.weakModeForTableObject(metaTable)} weakV=$isWeakV entries=${metaTable.length}',
          category: 'GC',
        );
      }
      if (!isWeakV) continue; // only weak-values relevant here

      final tableMap = metaTable;
      final keysToRemove = <dynamic>[];

      // Always drop __gc from a weak-values meta-owner before running
      // finalizers, regardless of the marking status of its value. Lua tests
      // expect that a __gc stored under a weak-values metatable does not run.
      // Support String, LuaString, or Value(LuaString) keys.
      for (final k in tableMap.keys) {
        String? ks;
        if (k is String) ks = k;
        if (k is LuaString) ks = k.toString();
        if (k is Value) {
          final kr = rawLuaSlot(k);
          if (kr is String) ks = kr;
          if (kr is LuaString) ks = kr.toString();
        }
        if (ks == '__gc') {
          keysToRemove.add(k);
          break;
        }
      }

      for (final entry in tableMap.entries) {
        final value = entry.value;
        // If value is a non-primitive GC object and not marked by the mark
        // phase, it should be cleared from this weak-values table.
        bool dead = false;
        if (value is Value) {
          if (!value.isPrimitiveLike && (!value.marked || value.isFreed)) {
            dead = true;
          }
        } else if (value is GCObject) {
          if (!value.marked) dead = true;
        }
        if (dead) {
          keysToRemove.add(entry.key);
        }
      }

      if (keysToRemove.isNotEmpty) {
        if (Logger.enabled) {
          Logger.debugLazy(
            () =>
                'Pre-finalizer cleanup: removing ${keysToRemove.length} entries from metatable ${canonicalOwner.hashCode}',
            category: 'GC',
          );
        }
        for (final k in keysToRemove) {
          tableMap.remove(k);
        }
        // Invalidate cache and recalculate credits after removing entries
        final ownerForCredits =
            canonicalOwner ?? Value.lookupCanonicalTableWrapper(metaTable);
        if (ownerForCredits != null) {
          _noteRawWeakTableMutation(ownerForCredits);
          MemoryCredits.instance.recalculate(ownerForCredits);
        } else {
          Value.invalidateStringKeyCache(tableMap);
        }
        if (Logger.enabled) {
          Logger.debugLazy(
            () =>
                'Pre-finalizer cleanup: remaining entries in meta ${canonicalOwner?.hashCode ?? 'raw'} => ${tableMap.length}',
            category: 'GC',
          );
        }
      }
    }
  }

  /// Additionally, before running finalizers, aggressively clean any all-weak
  /// (kv) tables referenced from the metatable of objects scheduled for
  /// finalization. This ensures assertions that inspect weak tables inside
  /// __gc see the cleared state even if earlier tracking missed an owner.
  void _preFinalizerAllWeakCleanup() {
    if (_toBeFinalized.isEmpty) return;
    for (final obj in _toBeFinalized) {
      if (obj is! Value) continue;
      final metaVal = obj.metatableRef;
      if (metaVal is! Value || !metaVal.isTable) continue;
      final metaMap = _rawGcTableMap(metaVal);
      for (final entry in metaMap.entries) {
        final val = entry.value;
        if (val is! Value || !val.isTable) continue;
        if (val.tableWeakMode != 'kv') continue;
        final tableMap = _rawGcTableMap(val);
        final keysToRemove = <dynamic>[];
        for (final e in tableMap.entries) {
          final k = e.key;
          final v = e.value;
          final keyDead =
              (k is Value && !k.marked) ||
              (_isCollectableNonPrimitiveGC(k) && !(k as GCObject).marked);
          final valueDead =
              (v is Value && (!v.marked || v.isFreed)) ||
              (_isCollectableNonPrimitiveGC(v) && !(v as GCObject).marked);
          if (keyDead || valueDead) {
            keysToRemove.add(k);
          }
        }
        if (keysToRemove.isNotEmpty) {
          if (Logger.enabled) {
            Logger.debugLazy(
              () =>
                  'Pre-finalizer kv cleanup: removing ${keysToRemove.length} entries from ${val.hashCode}',
              category: 'GC',
            );
          }
          for (final k in keysToRemove) {
            tableMap.remove(k);
          }
          // Invalidate cache and recalculate credits after removing entries
          _noteRawWeakTableMutation(val);
          MemoryCredits.instance.recalculate(val);
        }
      }
    }
  }

  /// Clears dead entries from weak-keys tables.
  /// Called after ephemeron convergence during major collection.
  void _clearWeakKeys() {
    // Fallback: if no ephemeron tables were recorded during traversal,
    // perform a last-chance scan to discover them, to avoid missing clears
    // due to wrapper/owner mismatches in complex scripts.
    if (ephemeronTables.isEmpty) {
      _collectWeakTablesFromGenerations();
    }
    Logger.debugLazy(
      () =>
          'Starting weak keys clearing for ${ephemeronTables.length} '
          'tables',
      category: 'GC',
    );
    Logger.debugLazy(
      () => 'In major collection: $_inMajorCollection',
      category: 'GC',
    );

    for (final table in ephemeronTables) {
      final tableMap = _rawGcTableMap(table);

      Logger.debugLazy(
        () =>
            'Checking weak keys table ${table.hashCode} with '
            '${tableMap.length} entries',
        category: 'GC',
      );

      for (final entry in tableMap.entries) {
        final key = entry.key;
        final value = entry.value;
        final keyMarked = _isMarkedWeakKey(key);
        final valueMarked = (value is GCObject) ? value.marked : false;

        if (Logger.enabled) {
          Logger.debugLazy(
            () =>
                'Entry: key=$key type=${key.runtimeType} (marked: $keyMarked) -> value=$value type=${value.runtimeType} (marked: $valueMarked)',
            category: 'GC',
          );
        }

        // In weak keys tables, remove entries where the key is dead. Be robust
        // against identity/tracking: if a non-primitive Value key is either
        // unmarked OR not tracked by generations, consider it dead.
        bool schedule = false;
        if (key is Value && !key.isPrimitiveLike) {
          final tracked = _isTrackedWeakKey(key);
          if (!_isMarkedWeakKey(key) || !tracked) {
            schedule = true;
          }
        } else if (key is GCObject && key is! Value) {
          if (!key.marked) schedule = true;
        }

        if (schedule) {
          if (Logger.enabled) {
            Logger.debugLazy(
              () =>
                  'Scheduling weak key removal for table ${table.hashCode} key=$key (marked=$keyMarked)',
              category: 'GC',
            );
          }
          _scheduleWeakKeyRemoval(table, entry.key);
        } else {
          _preserveWeakSurvivor(key);
          _preserveWeakSurvivor(value);
        }
      }
    }
    ephemeronTables.clear();
  }

  void _preserveWeakSurvivor(Object? candidate) {
    if (candidate is! GCObject) {
      return;
    }

    if (candidate is Value) {
      if (candidate.isFreed) {
        candidate.revive();
      }
      ensureTracked(candidate);
    }

    candidate.marked = true;
  }

  /// Separates objects in a generation into survivors and dead.
  /// Moves dead objects with finalizers to the _toBeFinalized list for later processing.
  void _separate(Generation gen) {
    Logger.debugLazy(
      () =>
          'Separate: ${gen == youngGen ? 'young' : 'old'} generation, '
          '${gen.objects.length} objects',
      category: 'GC',
    );
    List<int>? deadIndices;
    final objects = gen.objects;

    for (var index = 0; index < objects.length; index++) {
      final obj = objects[index];
      if (obj.marked) {
        // It's alive, keep it for the next cycle.
        obj.marked = false; // Unmark for the next GC cycle.
      } else {
        // It's dead (unreachable).
        bool hasGc = false;
        bool eligible = false;
        if (obj is Value) {
          hasGc = obj.hasMetamethod('__gc');
          // If the object's metamethods are stored in a metatable whose own
          // metatable declares __mode = 'v' (weak values), Lua does not treat
          // __gc as a strong finalizer hook. Do not schedule finalization.
          final metaOwner = obj.metatableRef;
          final Value? canonicalOwner = switch (metaOwner) {
            final Value value =>
              Value.lookupCanonicalTableWrapper(rawLuaSlot(value)) ?? value,
            _ => null,
          };
          final ownerWeakV = obj.metatableOwnerHasWeakValues;
          if (Logger.enabled && hasGc) {
            final mtInfo = (canonicalOwner is Value)
                ? (canonicalOwner.metatable?.keys.toString() ?? 'null')
                : 'n/a';
            final ownerMode = (canonicalOwner is Value)
                ? canonicalOwner.tableWeakMode
                : null;
            Logger.debugLazy(
              () =>
                  'Finalize check: obj=${obj.hashCode} hasGc=$hasGc eligible=${obj.finalizerEligible} owner=${(metaOwner is Value) ? metaOwner.hashCode : 'null'} owner.mtKeys=$mtInfo ownerMode=$ownerMode ownerWeakV=$ownerWeakV',
              category: 'GC',
            );
          }
          if (ownerWeakV) {
            if (Logger.enabled && hasGc) {
              Logger.debugLazy(
                () =>
                    'Finalizer suppressed due to weak-values meta-owner: obj=${obj.hashCode} owner=${(metaOwner as Value).hashCode}',
                category: 'GC',
              );
            }
            hasGc = false;
          }
          eligible = obj.finalizerEligible;
        }

        if (hasGc && eligible && !_alreadyFinalized.contains(obj)) {
          // It's finalizable and has not been finalized yet.
          // Add to the finalization list and "resurrect" it for this cycle.
          // It will be collected in the next GC cycle if still unreachable.
          Logger.debugLazy(
            () => 'To be finalized: ${obj.runtimeType} ${obj.hashCode}',
            category: 'GC',
          );
          _toBeFinalized.add(obj);
        } else {
          // It's truly dead (no finalizer or already finalized), so collect it.
          Logger.debugLazy(
            () => 'Free: ${obj.runtimeType} ${obj.hashCode}',
            category: 'GC',
          );
          MemoryCredits.instance.onFree(obj);
          obj.free();
          obj.gcSpace = null;
          (deadIndices ??= []).add(index);
        }
      }
    }

    if (deadIndices != null) gen._removeSweptObjects(deadIndices);
  }

  /// Calls finalizers for objects in the _toBeFinalized list.
  Future<void> _callFinalizersAsync() async {
    Logger.debugLazy(
      () => 'Calling finalizers for ${_toBeFinalized.length} objects',
      category: 'GC',
    );
    _finalizerActive = true;
    try {
      // According to Lua spec, finalizers are called in an unspecified order.
      // Make a copy of the list to avoid concurrent modification during iteration
      // (finalizers might trigger GC which could modify _toBeFinalized)
      final objectsToFinalize = _toBeFinalized.toList();
      _toBeFinalized.clear();

      for (final obj in objectsToFinalize) {
        if (obj is! Value) {
          if (Logger.enabled) {
            Logger.debugLazy(
              () =>
                  'Skip __gc for non-Value object during finalization: ${obj.runtimeType} ${obj.hashCode}',
              category: 'GC',
            );
          }
          continue;
        }

        final value = obj;

        // Skip running __gc if the object's metamethods are under a weak-values
        // metatable owner. In this case, Lua does not consider __gc a strong
        // finalizer hook.
        // Prefer the canonical wrapper for the object's metatable map,
        // falling back to the stored metatableRef when needed.
        Value? metaOwner = value.metatableRef;
        Value? canonicalOwner;
        try {
          final ownerMap = value.getMetatable();
          if (ownerMap != null) {
            final lookup = Value.lookupCanonicalTableWrapper(ownerMap);
            if (lookup != null) metaOwner = lookup;
          }
        } catch (_) {}
        if (metaOwner is Value) {
          try {
            canonicalOwner =
                Value.lookupCanonicalTableWrapper(rawLuaSlot(metaOwner)) ??
                metaOwner;
          } catch (_) {
            canonicalOwner = metaOwner;
          }
        }
        final ownerWeakV = value.metatableOwnerHasWeakValues;
        if (ownerWeakV) {
          if (Logger.enabled) {
            Logger.debugLazy(
              () =>
                  'Skip __gc due to weak-values meta-owner during finalization: obj=${value.hashCode} owner=${(canonicalOwner ?? metaOwner).hashCode}',
              category: 'GC',
            );
          }
          // Do not mark as finalized; allow normal collection to proceed.
          continue;
        }
        // Also re-check current metamethod under semantics; if absent, skip.
        if (value.getMetamethod('__gc') == null) {
          continue;
        }
        // Mark as finalized BEFORE calling __gc. This prevents re-finalization
        // if the object is resurrected and then becomes dead again.
        _alreadyFinalized.add(value);
        try {
          Logger.debugLazy(
            () => 'Run finalizer: ${value.runtimeType} ${value.hashCode}',
            category: 'GC',
          );
          await value.callMetamethodAsync('__gc', [value]);
        } catch (e) {
          // Errors in finalizers are reported but not propagated.
          Logger.debugLazy(() => 'Error in finalizer: $e', category: 'GC');
        }
      }
    } finally {
      _finalizerActive = false;
    }
  }

  /// Performs a minor collection, which only traverses the young generation.
  ///
  /// As described in the Lua 5.4 reference manual section 2.5.2:
  /// "In generational mode, the collector does frequent minor collections,
  /// which traverses only objects recently created."
  ///
  /// Objects that survive a minor collection are promoted to the old generation.
  void minorCollection(List<Object?> roots) {
    if (isHostManaged) {
      return;
    }
    Logger.debugLazy(() => 'Minor collection start', category: 'GC');
    _cycleComplete = false;
    _dirtyFrameRoots.clear();
    _currentPhase = GCPhase.idle;
    _resetMarkingQueue();

    // Minor collections start a fresh mark phase. Clear stale marks on all
    // tracked objects first; otherwise a previously marked young parent scope
    // can short-circuit traversal and hide still-live children (for example a
    // do-block local captured only through its parent environment chain).
    var clearedMarks = 0;
    for (final obj in youngGen.objects) {
      if (obj.marked) {
        obj.marked = false;
        clearedMarks++;
      }
    }
    for (final obj in oldGen.objects) {
      if (obj.marked) {
        obj.marked = false;
        clearedMarks++;
      }
    }
    for (final root in roots) {
      if (root is GCObject && root.marked) {
        root.marked = false;
        clearedMarks++;
      }
    }
    if (clearedMarks > 0) {
      Logger.debugLazy(
        () => 'Minor reset cleared $clearedMarks stale root marks',
        category: 'GC',
      );
    }

    // Use the remembered set (write barrier) instead of scanning all old-gen
    // objects. If the remembered set is empty, fall back to scanning all old
    // objects to remain safe.
    final remembered = _rememberedSet.toList(growable: false);
    _rememberedSet.clear();
    final minorRoots = remembered.isNotEmpty
        ? [...roots, ...remembered]
        : [...roots, ...oldGen.objects];

    // Mark from roots
    _markRoots(minorRoots);

    // Minor collections also need all-weak clearing for old kv tables that
    // receive young entries. Otherwise an old all-weak table is treated as a
    // strong root for its newest entries and reproduces the upstream Lua
    // 5.4 generational GC bug guarded by gengc.lua.
    _clearAllWeak();

    final survivors = <GCObject>[];
    for (final obj in youngGen.objects) {
      if (obj.marked) {
        obj.marked = false; // unmark for next cycle
        survivors.add(obj);
      } else {
        final needsFinalizer =
            obj is Value &&
            obj.hasMetamethod('__gc') &&
            !obj.metatableOwnerHasWeakValues &&
            !_alreadyFinalized.contains(obj);
        if (needsFinalizer) {
          Logger.debugLazy(
            () => 'Minor queued finalizer: ${obj.runtimeType} ${obj.hashCode}',
            category: 'GC',
          );
          _toBeFinalized.add(obj);
          survivors.add(obj);
        } else {
          final credits = obj.estimatedSize;
          Logger.debugLazy(
            () =>
                'Minor free: ${obj.runtimeType} ${obj.hashCode}, '
                'credits=${(credits / 1024).toStringAsFixed(2)} KB',
            category: 'GC',
          );
          MemoryCredits.instance.onFree(obj);
          obj.free();
        }
      }
    }

    // Promote all survivors of a minor collection to the old generation.
    for (final obj in survivors) {
      promote(obj);
    }

    youngGen.clear();

    _lastMinorBytes = estimateMemoryUse();
    _cycleComplete = true;
    _resetMarkingQueue();
    _dirtyFrameRoots.clear();
    _currentPhase = GCPhase.idle;
    Logger.debugLazy(() => 'Minor collection end', category: 'GC');
    Logger.debugLazy(() => 'Minor collection complete', category: 'GC');
  }

  /// Performs a major collection, which traverses all objects in both generations.
  ///
  /// As described in the Lua 5.4 reference manual section 2.5.2:
  /// "If after a minor collection the use of memory is still above a limit,
  /// the collector does a stop-the-world major collection, which traverses all objects."
  ///
  /// During a major collection, finalizers are run for objects with __gc metamethods.
  Future<void> majorCollection(List<Object?> roots) async {
    if (isHostManaged) {
      return;
    }
    Logger.debugLazy(() => 'Major collection start', category: 'GC');
    _cycleComplete = false;
    _dirtyFrameRoots.clear();
    _currentPhase = GCPhase.idle;
    _resetMarkingQueue();
    _inMajorCollection = true;
    _weakScanRoots = HashSet<GCObject>.identity();
    if (Logger.enabled) {
      Logger.debugLazy(
        () =>
            'Major pre-count: young=${youngGen.objects.length} old=${oldGen.objects.length}',
        category: 'GC',
      );
    }

    // Ensure all objects participate in this major collection cycle.
    // Without clearing existing marks, objects touched by prior incremental
    // passes remain marked and skip traversal, which breaks weak-table logic.
    _resetMarksForMajorCycle();

    // Clear weak table tracking lists from previous collection
    weakValuesTables.clear();
    ephemeronTables.clear();
    allWeakTables.clear();

    // Phase 1: Mark all reachable objects
    _markRoots(roots);

    // Ensure top-level locals (Boxes in the active environment chains for the
    // provided roots) are discovered before weak clearing. This guarantees
    // discovery order so live locals are marked when we clear kv tables,
    // without unintentionally pulling in the interpreter's global environment
    // when tests use custom, isolated Environment roots.
    try {
      final visited = HashSet<Environment>.identity();
      for (final root in roots) {
        if (root is! Environment) continue;
        Environment? env = root;
        while (env != null && visited.add(env)) {
          for (final boxed in env.values.values) {
            final val = boxed.value;
            if (val is GCObject) {
              _discover(val);
            }
          }
          env = env.parent;
        }
      }
    } catch (_) {}

    _collectWeakTablesFromGenerations();
    // The marker defers values of weak-key tables until convergence. Search
    // those values and any skipped containers for additional weak owners.
    final weakScanRoots = _weakScanRoots!..addAll(ephemeronTables);
    _weakScanRoots = null;
    if (weakScanRoots.isNotEmpty) _collectWeakTablesFromRoots(weakScanRoots);

    // Phase 2: Ephemeron convergence for weak keys tables (while objects are still marked)
    _convergeEphemerons();

    // Phase 3: Clear weak table entries (while objects are still marked)
    _clearWeakValues();
    _clearWeakKeys();
    _clearAllWeak();

    // Phase 4: Separate survivors from dead, and identify finalizables
    final beforeYoung = youngGen.objects.length;
    final beforeOld = oldGen.objects.length;
    _separate(youngGen);
    _separate(oldGen);
    if (Logger.enabled) {
      Logger.debugLazy(
        () =>
            'Major post-separate: young=${youngGen.objects.length} (was $beforeYoung) old=${oldGen.objects.length} (was $beforeOld)',
        category: 'GC',
      );
    }

    // Phase 5: Clean weak-values in metatables of objects scheduled for
    // finalization, so __gc stored via weak-values will be cleared before we
    // attempt to run finalizers (matches Lua semantics for this scenario).
    _preFinalizerWeakValuesCleanup();
    _preFinalizerAllWeakCleanup();

    // Phase 6: Re-mark objects to be finalized to handle resurrection
    for (final obj in _toBeFinalized) {
      _discover(obj);
    }

    // Phase 7: Run finalizers for objects collected in this cycle.
    // Expose the finalizing phase so that observation-sensitive operations
    // (like next()/pairs over weak-keys tables) can see entries until removals
    // are applied after finalizers, matching Lua semantics.
    _currentPhase = GCPhase.finalizing;
    await _callFinalizersAsync();
    await drainPendingAsyncFinalizers();
    // Note: We intentionally keep phase as finalizing until after applying
    // pending weak-key removals so iterators in finalizers can observe keys.

    // Weak keys/all-weak entries are only cleared after finalizers run to
    // match Lua's observation order during __gc metamethods.
    _applyPendingWeakRemovals();

    _lastMajorBytes = estimateMemoryUse();
    _cycleComplete =
        true; // The full cycle (including finalization) is now complete
    _resetMarkingQueue();
    _dirtyFrameRoots.clear();
    _currentPhase = GCPhase.idle;
    _inMajorCollection = false;
    // Ensure tracking lists are empty post-collection per tests and spec
    weakValuesTables.clear();
    ephemeronTables.clear();
    allWeakTables.clear();
    Logger.debugLazy(() => 'Major collection complete', category: 'GC');
  }

  void _collectWeakTablesFromGenerations() {
    final beforeK = ephemeronTables.length;
    final beforeV = weakValuesTables.length;
    final beforeKV = allWeakTables.length;
    void scan(Generation gen) {
      final snapshot = List<GCObject>.from(gen.objects);
      for (final obj in snapshot) {
        // Only consider tables that survived the mark phase. Unreachable
        // weak tables must not influence clearing; enlisting them here would
        // allow their entries to preserve otherwise collectable keys/values
        // during _clearWeakValues/_clearWeakKeys, violating Lua semantics.
        if (!obj.marked) {
          continue;
        }
        if (obj is Value && obj.isTable) {
          final mode = obj.tableWeakMode;
          if (Logger.enabled && mode != null) {
            Logger.debugLazy(
              () =>
                  'Weak table candidate in gen(${gen == youngGen ? 'young' : 'old'}): table=${obj.hashCode} mode=$mode',
              category: 'GC',
            );
          }
          if (mode == 'k') {
            if (!ephemeronTables.contains(obj)) ephemeronTables.add(obj);
          } else if (mode == 'v') {
            if (!weakValuesTables.contains(obj)) weakValuesTables.add(obj);
          } else if (mode == 'kv') {
            if (!allWeakTables.contains(obj)) allWeakTables.add(obj);
          }
          // Also consider the object's metatable as a weak table owner if its
          // own metatable declares __mode. This captures cases like
          // setmetatable(getmetatable(u), { __mode = 'v' }) where weakness
          // applies to entries in the metatable of 'u'.
          final metaOwner = obj.metatableRef;
          if (metaOwner is Value && metaOwner.isTable) {
            final metaMode = metaOwner.tableWeakMode;
            if (Logger.enabled && metaMode != null) {
              Logger.debugLazy(
                () =>
                    'Weak meta-owner in gen(${gen == youngGen ? 'young' : 'old'}): table=${metaOwner.hashCode} mode=$metaMode (owner=${obj.hashCode})',
                category: 'GC',
              );
            }
            if (metaMode == 'k') {
              if (!ephemeronTables.contains(metaOwner)) {
                ephemeronTables.add(metaOwner);
              }
            } else if (metaMode == 'v') {
              if (!weakValuesTables.contains(metaOwner)) {
                weakValuesTables.add(metaOwner);
              }
            } else if (metaMode == 'kv') {
              if (!allWeakTables.contains(metaOwner)) {
                allWeakTables.add(metaOwner);
              }
            }
          }
        }
      }
    }

    scan(youngGen);
    scan(oldGen);
    if (Logger.enabled) {
      Logger.debugLazy(
        () =>
            'Weak table tracking: k:$beforeK->${ephemeronTables.length} v:$beforeV->${weakValuesTables.length} kv:$beforeKV->${allWeakTables.length}',
        category: 'GC',
      );
    }
  }

  void _collectWeakTablesFromRoots(Set<GCObject> roots) {
    final visited = HashSet<Object>.identity();

    void scan(Object? obj) {
      if (obj == null || (obj is Value && obj.isRawPrimitive)) return;
      if (!visited.add(obj)) return;
      // Explicit scan roots can carry a mark from before enrollment. For
      // other local objects the marker already followed the strong edges.
      // Weak tables still need their mode-specific traversal below.
      if (obj is GCObject && obj.marked && !roots.contains(obj)) {
        final space = obj.gcSpace;
        if (space != null &&
            (space == GCGenerationSpace.young ? youngGen : oldGen).contains(
              obj,
            ) &&
            (obj is! Value || !obj.isTable || obj.tableWeakMode == null)) {
          return;
        }
      }

      if (obj is Value) {
        if (obj.isTable) {
          final mode = obj.tableWeakMode;
          if (mode == 'k') {
            if (!ephemeronTables.contains(obj)) ephemeronTables.add(obj);
          } else if (mode == 'v') {
            if (!weakValuesTables.contains(obj)) weakValuesTables.add(obj);
          } else if (mode == 'kv') {
            if (!allWeakTables.contains(obj)) allWeakTables.add(obj);
          }

          final bool strongKeys = mode != 'k' && mode != 'kv';
          final bool strongValues = mode != 'v' && mode != 'kv';
          for (final ref in obj.getReferencesForGC(
            strongKeys: strongKeys,
            strongValues: strongValues,
          )) {
            scan(ref);
          }
          return;
        }
        for (final ref in obj.getReferences()) {
          scan(ref);
        }
        return;
      }

      if (obj is GCObject) {
        for (final ref in obj.getReferences()) {
          scan(ref);
        }
        return;
      }

      if (obj is Map) {
        final owner = Value.lookupCanonicalTableWrapper(obj);
        if (owner != null) {
          scan(owner);
          return;
        }
        obj.forEach((k, v) {
          if (k is GCObject || k is Value) scan(k);
          if (v is GCObject || v is Value) scan(v);
        });
        return;
      }

      if (obj is Iterable) {
        for (final item in obj) {
          if (item is GCObject || item is Value) scan(item);
        }
        return;
      }
    }

    for (final root in roots) {
      scan(root);
    }

    if (Logger.enabled) {
      Logger.debugLazy(
        () =>
            'Weak table tracking (root scan): k=${ephemeronTables.length} v=${weakValuesTables.length} kv=${allWeakTables.length}',
        category: 'GC',
      );
    }
  }

  void _resetMarksForMajorCycle() {
    int clearedCount = 0;
    void clearMarks(Generation gen) {
      for (final obj in gen.objects) {
        if (obj.marked) {
          obj.marked = false;
          clearedCount++;
        }
      }
    }

    clearMarks(youngGen);
    clearMarks(oldGen);

    for (final obj in _toBeFinalized) {
      obj.marked = false;
      clearedCount++;
    }

    void unmark(Object? root) {
      if (root is GCObject && root.marked) {
        root.marked = false;
        clearedCount++;
      }
    }

    unmark(_runtime.getCurrentEnv());
    unmark(_runtime.callStack);
    unmark(_runtime.evalStack);
    unmark(_runtime.getCurrentCoroutine());
    unmark(_runtime.getMainThread());

    void unmarkEnvChain(Environment? env) {
      final visited = HashSet<Environment>.identity();
      Environment? current = env;
      while (current != null && visited.add(current)) {
        if (current.marked) {
          current.marked = false;
          clearedCount++;
        }
        current = current.parent;
      }
    }

    unmarkEnvChain(_runtime.getCurrentEnv());

    Logger.debugLazy(
      () =>
          'Reset $clearedCount marks before major collection '
          '(young=${youngGen.objects.length}, old=${oldGen.objects.length})',
      category: 'GC',
    );
  }

  /// Returns the current tracked memory credits without rescanning.
  ///
  /// Credits are maintained incrementally via onAllocate/onFree/onPromote calls.
  /// For debugging or validation, use [validateMemoryTracking()] instead.
  int estimateMemoryUse() {
    if (isHostManaged) {
      return 0;
    }
    return MemoryCredits.instance.totalCredits;
  }

  /// Validates credit tracking by rescanning all generations.
  ///
  /// This is for debugging only - normal operation should not need this.
  /// Returns true if tracked credits match actual generation contents.
  bool validateMemoryTracking() {
    if (isHostManaged) {
      return true;
    }
    final beforeTotal = MemoryCredits.instance.totalCredits;
    MemoryCredits.instance.reconcileGenerations(
      young: youngGen.objects,
      old: oldGen.objects,
    );
    final afterTotal = MemoryCredits.instance.totalCredits;
    return beforeTotal == afterTotal;
  }

  /// Performs a garbage collection cycle if needed based on memory usage.
  ///
  /// This method decides whether to perform a minor or major collection
  /// based on the current memory usage compared to the usage after the
  /// previous collections, using the minor and major multipliers.
  Future<void> collect(List<Object?> roots) async {
    if (isHostManaged) {
      return;
    }
    final currentBytes = estimateMemoryUse();

    // Check if we need a major collection
    if (currentBytes > _lastMajorBytes * (1 + majorMultiplier / 100)) {
      await majorCollection(roots);
    }
    // Check if we need a minor collection
    else if (currentBytes > _lastMinorBytes * (1 + minorMultiplier / 100)) {
      minorCollection(roots);
    }
  }

  /// Performs one step while the collector is in generational mode.
  ///
  /// Unlike [collect], a generational "step" should always do work. Lua's
  /// generational steps are typically minor collections, escalating to a major
  /// collection only when the major threshold is exceeded.
  Future<bool> performGenerationalStep(List<Object?> roots) async {
    if (isHostManaged) {
      return false;
    }
    final currentBytes = estimateMemoryUse();
    if (currentBytes > _lastMajorBytes * (1 + majorMultiplier / 100)) {
      await majorCollection(roots);
      return true;
    }

    minorCollection(roots);
    return true;
  }

  /// Convenience method for major collection using the built root set.
  /// This is the main entry point for triggering major collections.
  Future<void> collectMajor() async {
    if (isHostManaged) {
      return;
    }
    final roots = buildRootSet(_runtime);
    await majorCollection(roots);
  }
}
