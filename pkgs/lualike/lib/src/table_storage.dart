import 'dart:collection';
import 'dart:typed_data';

import 'package:lualike/src/number_limits.dart';
import 'package:lualike/src/lua_string.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/value.dart';

bool isLuaNilValue(Object? value) =>
    value == null || (value is Value && rawLuaSlot(value) == null);

int luaTableLengthBoundary(bool Function(int index) hasValueAt) {
  if (!hasValueAt(1)) {
    return 0;
  }

  var lower = 1;

  // Prefer an early local border when a table has holes near the start.
  const linearProbeLimit = 64;
  while (lower < linearProbeLimit) {
    final nextIndex = lower + 1;
    if (!hasValueAt(nextIndex)) {
      return lower;
    }
    lower = nextIndex;
  }

  var upper = lower;
  while (upper < NumberLimits.maxInteger) {
    final nextUpper = upper > (NumberLimits.maxInteger ~/ 2)
        ? NumberLimits.maxInteger
        : upper * 2;
    if (!hasValueAt(nextUpper)) {
      upper = nextUpper;
      break;
    }
    if (nextUpper == NumberLimits.maxInteger) {
      return NumberLimits.maxInteger;
    }
    lower = nextUpper;
    upper = nextUpper;
  }

  while (upper - lower > 1) {
    final middle = lower + ((upper - lower) >> 1);
    if (hasValueAt(middle)) {
      lower = middle;
    } else {
      upper = middle;
    }
  }

  return lower;
}

int luaTableLengthFromMap(Map<dynamic, dynamic> map) {
  bool hasValueAt(int index) {
    final directValue = map[index];
    if (!isLuaNilValue(directValue)) {
      return true;
    }

    final numericValue = map[index.toDouble()];
    return !isLuaNilValue(numericValue);
  }

  return luaTableLengthBoundary(hasValueAt);
}

class TableStorage extends MapBase<dynamic, dynamic> {
  TableStorage();

  factory TableStorage.from(Map<dynamic, dynamic> other) {
    final storage = TableStorage();
    other.forEach((key, value) {
      storage[key] = value;
    });
    return storage;
  }

  final List<dynamic> _array = <dynamic>[];
  Uint8List _occupied = Uint8List(0);
  final _hash = HashMap<dynamic, _HashEntry>();
  final _deletedHashSuccessors = HashMap<Object?, _DeletedHashEntry>();
  late final _deletionOrder = LinkedList<_DeletedHashEntry>();
  final LinkedHashMap<int, Object?> _deletedDenseIndices =
      LinkedHashMap<int, Object?>();
  int _reservedHashSlots = 0;
  dynamic _hashHead;
  dynamic _hashTail;

  int _arrayCount = 0;
  int _hashCount = 0;
  // Once a hash entry could reference the Lua heap, keep scanning until clear.
  bool _hashMayContainReferences = false;

  static bool _isScalar(Object? value) =>
      value is String || value is num || value is bool || value is BigInt;
  int _rawStringKeyChars = 0;

  /// Version counter incremented on every mutation.
  /// Used by inline caches to detect stale entries.
  int icVersion = 0;

  // Shared by every Value wrapper for this storage.
  Map<String, dynamic>? registeredMetatable;
  bool usedAsMetatable = false;

  static const int _maxArraySize = 1 << 20; // ~1M entries
  static const int _maxDeletedIterationKeys = 256;
  static const int _minOccupiedCapacity = 8;

  static int _rawStringKeyCharsFor(Object? key) {
    if (key is String) {
      return key.length;
    }
    if (key is LuaString) {
      return key.length;
    }
    return 0;
  }

  int? _arrayIndexFor(Object? key) {
    if (key is int) {
      if (key > 0) return key - 1;
      return null;
    }
    if (key is num) {
      if (key is double && !key.isFinite) {
        return null;
      }
      final intKey = key.toInt();
      if (intKey > 0 && intKey.toDouble() == key.toDouble()) {
        return intKey - 1;
      }
    }
    return null;
  }

  bool _shouldUseArray(int oneBasedIndex) {
    if (oneBasedIndex <= 0) return false;
    if (oneBasedIndex == _array.length + 1) return true;
    if (oneBasedIndex <= _array.length) return true;
    if (oneBasedIndex > _maxArraySize) return false;
    if (_array.isEmpty) return oneBasedIndex <= 32;
    return oneBasedIndex <= (_array.length * 2);
  }

  @override
  dynamic operator [](Object? key) {
    final arrayIdx = _arrayIndexFor(key);
    if (arrayIdx != null) {
      if (arrayIdx < _array.length) {
        if (arrayIdx < _occupied.length && _occupied[arrayIdx] != 0) {
          final value = _array[arrayIdx];
          return isLuaListHole(value) ? null : value;
        }
      }
      return _hash[key]?.value;
    }
    return _hash[key]?.value;
  }

  @override
  void operator []=(dynamic key, dynamic value) {
    icVersion++;
    final oneBasedIndex = _arrayIndexFor(key);
    if (value == null) {
      remove(key);
      return;
    }

    if (oneBasedIndex != null && _shouldUseArray(oneBasedIndex + 1)) {
      final arrayIdx = oneBasedIndex;
      if (arrayIdx < _array.length) {
        if (arrayIdx >= _occupied.length) {
          _growOccupied(arrayIdx + 1);
        }
        final wasEmpty = _occupied[arrayIdx] == 0;
        _array[arrayIdx] = value;
        if (wasEmpty) {
          _occupied[arrayIdx] = 1;
          _arrayCount++;
        }
        _deletedDenseIndices.remove(arrayIdx + 1);
      } else if (arrayIdx == _array.length) {
        _array.add(value);
        _growOccupied(arrayIdx + 1);
        _occupied[arrayIdx] = 1;
        _arrayCount++;
        _deletedDenseIndices.remove(arrayIdx + 1);
      } else {
        ensureArrayCapacity(arrayIdx + 1);
        _array[arrayIdx] = value;
        _occupied[arrayIdx] = 1;
        _arrayCount++;
        _deletedDenseIndices.remove(arrayIdx + 1);
      }
      _removeHashKey(key, recordDeletedSuccessor: false);
      return;
    }

    if (!_hashMayContainReferences && (!_isScalar(key) || !_isScalar(value))) {
      _hashMayContainReferences = true;
    }
    final entry = _hash[key];
    if (entry == null) {
      _appendHashEntry(key, value);
      _hashCount++;
      _rawStringKeyChars += _rawStringKeyCharsFor(key);
    } else {
      entry.value = value;
    }
    _deletedHashSuccessors.remove(key)?.unlink();
  }

  @override
  void clear() {
    _array.clear();
    _occupied = Uint8List(0);
    _hash.clear();
    _hashMayContainReferences = false;
    if (_deletedHashSuccessors.isNotEmpty) {
      _deletionOrder.clear();
      _deletedHashSuccessors.clear();
    }
    _deletedDenseIndices.clear();
    _hashHead = null;
    _hashTail = null;
    _arrayCount = 0;
    _hashCount = 0;
    _rawStringKeyChars = 0;
  }

  /// Appends [value] at the next sequential integer slot.
  void append(dynamic value) {
    final idx = _array.length;
    _array.add(value);
    _growOccupied(idx + 1);
    _occupied[idx] = 1;
    _arrayCount++;
    _deletedDenseIndices.remove(idx + 1);
    _removeHashKey(idx + 1, recordDeletedSuccessor: false);
  }

  /// Writes [value] at the (1-based) [index], leaving holes as necessary.
  /// Assumes [index] > 0.
  void setDense(int index, dynamic value) {
    if (index <= 0 || index > _maxArraySize) {
      this[index] = value;
      return;
    }

    final arrayIdx = index - 1;
    if (arrayIdx == _array.length) {
      _array.add(value);
      _growOccupied(arrayIdx + 1);
      _occupied[arrayIdx] = 1;
      _arrayCount++;
      _deletedDenseIndices.remove(index);
      _removeHashKey(index, recordDeletedSuccessor: false);
      return;
    }
    if (arrayIdx >= 0 && arrayIdx < _array.length) {
      _array[arrayIdx] = value;
      if (arrayIdx >= _occupied.length) {
        _growOccupied(arrayIdx + 1);
      }
      if (_occupied[arrayIdx] == 0) {
        _occupied[arrayIdx] = 1;
        _arrayCount++;
      }
      _deletedDenseIndices.remove(index);
      _removeHashKey(index, recordDeletedSuccessor: false);
      return;
    }
    ensureArrayCapacity(index);
    _array[index - 1] = value;
    _occupied[index - 1] = 1;
    _arrayCount++;
    _deletedDenseIndices.remove(index);
    _removeHashKey(index, recordDeletedSuccessor: false);
  }

  void ensureArrayCapacity(int capacity) {
    if (capacity <= 0) return;
    final target = capacity > _maxArraySize ? _maxArraySize : capacity;
    if (target <= _array.length) return;
    _array.length = target;
    _growOccupied(target);
  }

  void reserveHashCapacity(int capacity) {
    if (capacity <= 0) {
      return;
    }
    if (capacity > _reservedHashSlots) {
      _reservedHashSlots = capacity;
    }
  }

  void _growOccupied(int requiredLength) {
    final required = requiredLength > _maxArraySize
        ? _maxArraySize
        : requiredLength;
    if (required <= _occupied.length) {
      return;
    }

    var target = _occupied.isEmpty ? _minOccupiedCapacity : _occupied.length;
    while (target < required) {
      final doubled = target << 1;
      target = doubled > _maxArraySize ? _maxArraySize : doubled;
    }

    final next = Uint8List(target);
    if (_occupied.isNotEmpty) {
      next.setRange(0, _occupied.length, _occupied);
    }
    _occupied = next;
  }

  @override
  Iterable<dynamic> get keys sync* {
    final occupied = _occupied;
    final limit = occupied.length < _array.length
        ? occupied.length
        : _array.length;
    for (var i = 0; i < limit; i++) {
      if (occupied[i] != 0) {
        yield i + 1;
      }
    }
    var key = _hashHead;
    while (key != null) {
      yield key;
      key = _hash[key]?.nextKey;
    }
  }

  @override
  dynamic remove(Object? key) {
    icVersion++;
    final arrayIdx = _arrayIndexFor(key);
    if (arrayIdx != null) {
      if (arrayIdx >= _array.length) {
        return _removeHashKey(key);
      }
      if (arrayIdx >= _occupied.length || _occupied[arrayIdx] == 0) {
        return _removeHashKey(key);
      }
      final current = _array[arrayIdx];
      _array[arrayIdx] = null;
      _occupied[arrayIdx] = 0;
      _arrayCount--;
      _recordDeletedDenseIndex(arrayIdx + 1);
      if (arrayIdx == _array.length - 1) {
        _trimArray();
      }
      return isLuaListHole(current) ? null : current;
    }
    return _removeHashKey(key);
  }

  void _trimArray() {
    var newLength = _array.length;
    while (newLength > 0 && _occupied[newLength - 1] == 0) {
      newLength--;
    }
    if (newLength != _array.length) {
      _array.length = newLength;
    }
  }

  @override
  bool containsKey(Object? key) {
    final arrayIdx = _arrayIndexFor(key);
    if (arrayIdx != null) {
      if (arrayIdx < _array.length && arrayIdx < _occupied.length) {
        if (_occupied[arrayIdx] != 0) {
          return true;
        }
      }
      return _hash.containsKey(key);
    }
    return _hash.containsKey(key);
  }

  @override
  int get length => _arrayCount + _hashCount;

  int get arrayLength => _array.length;
  int get reservedHashSlots => _reservedHashSlots;
  int get rawStringKeyChars => _rawStringKeyChars;

  /// Visits all live hash keys stored in this table.
  ///
  /// Dense integer keys are implicit in [_array] and are intentionally omitted,
  /// as internal GC traversal only needs collectable keys.
  void forEachStoredHashKey(void Function(dynamic key) visit) {
    var key = _hashHead;
    while (key != null) {
      visit(key);
      key = _hash[key]?.nextKey;
    }
  }

  /// Visits all live values stored in this table without going through
  /// [MapBase.keys] / [MapBase.values] wrappers.
  void forEachStoredValue(void Function(dynamic value) visit) {
    _forEachDenseValue(visit);
    var key = _hashHead;
    while (key != null) {
      visit(_hash[key]?.value);
      key = _hash[key]?.nextKey;
    }
  }

  /// Visits strong table entries for GC. Marking does not require Lua
  /// iteration order, so scan the backing hash directly.
  void visitStrongEntries({
    bool referencesOnly = false,
    required bool strongKeys,
    required bool strongValues,
    required void Function(Object?) visit,
  }) {
    if (strongValues) _forEachDenseValue(visit);
    if (referencesOnly && !_hashMayContainReferences) return;
    if (strongKeys || strongValues) {
      _hash.forEach((key, entry) {
        if (strongKeys) visit(key);
        if (strongValues) visit(entry.value);
      });
    }
  }

  void _forEachDenseValue(void Function(dynamic value) visit) {
    final occupied = _occupied;
    final limit = occupied.length < _array.length
        ? occupied.length
        : _array.length;
    for (var index = 0; index < limit; index++) {
      if (occupied[index] != 0) {
        visit(_array[index]);
      }
    }
  }

  dynamic arrayValueAt(int oneBasedIndex) {
    if (oneBasedIndex <= 0) return _hash[oneBasedIndex]?.value;
    final dense = _denseValueAt(oneBasedIndex);
    if (dense.found) return dense.value;
    return _hash[oneBasedIndex]?.value;
  }

  dynamic denseValueAt(int oneBasedIndex) {
    if (oneBasedIndex <= 0) return null;
    return _denseValueAt(oneBasedIndex).value;
  }

  ({bool found, dynamic value}) _denseValueAt(int oneBasedIndex) {
    final idx = oneBasedIndex - 1;
    if (idx < _array.length && idx < _occupied.length) {
      if (_occupied[idx] != 0) {
        final value = _array[idx];
        return (found: true, value: isLuaListHole(value) ? null : value);
      }
    }
    return (found: false, value: null);
  }

  bool hasPositiveIntegerValueAt(int oneBasedIndex) {
    if (oneBasedIndex <= 0) {
      return false;
    }

    final idx = oneBasedIndex - 1;
    if (idx < _array.length &&
        idx < _occupied.length &&
        _occupied[idx] != 0 &&
        !isLuaNilValue(_array[idx])) {
      return true;
    }

    final hashValue = _hash[oneBasedIndex]?.value;
    return !isLuaNilValue(hashValue);
  }

  int luaLengthBoundary() => luaTableLengthBoundary(hasPositiveIntegerValueAt);

  int highestPositiveIntegerKey() {
    var maxIndex = 0;

    for (var index = _array.length - 1; index >= 0; index--) {
      if (index >= _occupied.length || _occupied[index] == 0) {
        continue;
      }
      final value = _array[index];
      if (!isLuaNilValue(value)) {
        maxIndex = index + 1;
        break;
      }
    }

    var key = _hashHead;
    while (key != null) {
      final value = _hash[key]?.value;
      if (!isLuaNilValue(value)) {
        final arrayIndex = _arrayIndexFor(key);
        if (arrayIndex != null) {
          final oneBasedIndex = arrayIndex + 1;
          if (oneBasedIndex > maxIndex) {
            maxIndex = oneBasedIndex;
          }
        }
      }
      key = _hash[key]?.nextKey;
    }

    return maxIndex;
  }

  bool containsIterationKey(Object? key) =>
      _hash.containsKey(key) ||
      _deletedHashSuccessors.containsKey(key) ||
      switch (_arrayIndexFor(key)) {
        final index? => _deletedDenseIndices.containsKey(index + 1),
        _ => false,
      };

  bool containsDenseIterationIndex(int oneBasedIndex) {
    if (oneBasedIndex <= 0) {
      return false;
    }
    if (denseValueAt(oneBasedIndex) != null) {
      return true;
    }
    return _deletedDenseIndices.containsKey(oneBasedIndex);
  }

  MapEntry<dynamic, dynamic>? firstHashEntry() {
    final key = _resolveNextLiveHashKey(_hashHead);
    if (key == null) {
      return null;
    }
    return MapEntry(key, _hash[key]?.value);
  }

  MapEntry<dynamic, dynamic>? nextHashEntryAfter(Object? key) {
    final nextKey = _nextLiveHashKeyAfter(key);
    if (nextKey == null) {
      return null;
    }
    return MapEntry(nextKey, _hash[nextKey]?.value);
  }

  Iterable<MapEntry<dynamic, dynamic>> get hashEntries sync* {
    var key = _resolveNextLiveHashKey(_hashHead);
    while (key != null) {
      final value = _hash[key]?.value;
      if (!isLuaNilValue(value)) {
        yield MapEntry(key, value);
      }
      key = _resolveNextLiveHashKey(_hash[key]?.nextKey);
    }
  }

  void _appendHashEntry(dynamic key, dynamic value) {
    _hash[key] = _HashEntry(value, previousKey: _hashTail);
    if (_hashTail != null) {
      _hash[_hashTail]?.nextKey = key;
    } else {
      _hashHead = key;
    }
    _hashTail = key;
  }

  dynamic _removeHashKey(Object? key, {bool recordDeletedSuccessor = true}) {
    final removed = _hash.remove(key);
    if (removed == null) {
      return null;
    }
    _rawStringKeyChars -= _rawStringKeyCharsFor(key);
    final previousKey = removed.previousKey;
    final nextKey = removed.nextKey;
    if (previousKey != null) {
      _hash[previousKey]?.nextKey = nextKey;
    } else {
      _hashHead = nextKey;
    }
    if (nextKey != null) {
      _hash[nextKey]?.previousKey = previousKey;
    } else {
      _hashTail = previousKey;
    }

    if (recordDeletedSuccessor) {
      _recordDeletedHashSuccessor(key, nextKey);
    }

    _hashCount--;
    return removed.value;
  }

  void _recordDeletedHashSuccessor(Object? key, dynamic nextKey) {
    final entry = _DeletedHashEntry(key, nextKey);
    _deletedHashSuccessors.remove(key)?.unlink();
    _deletedHashSuccessors[key] = entry;
    _deletionOrder.add(entry);
    if (_deletedHashSuccessors.length > _maxDeletedIterationKeys) {
      final oldest = _deletionOrder.first;
      oldest.unlink();
      _deletedHashSuccessors.remove(oldest.key);
    }
  }

  void _recordDeletedDenseIndex(int oneBasedIndex) {
    _deletedDenseIndices.remove(oneBasedIndex);
    _deletedDenseIndices[oneBasedIndex] = null;
    while (_deletedDenseIndices.length > _maxDeletedIterationKeys) {
      _deletedDenseIndices.remove(_deletedDenseIndices.keys.first);
    }
  }

  dynamic _resolveNextLiveHashKey(dynamic key) {
    var candidate = key;
    var remaining = _deletedHashSuccessors.length + _hash.length + 1;
    while (candidate != null) {
      if (remaining-- <= 0) {
        return null;
      }
      if (_hash.containsKey(candidate)) {
        return candidate;
      }
      if (_deletedHashSuccessors.containsKey(candidate)) {
        candidate = _deletedHashSuccessors[candidate]?.successor;
        continue;
      }
      return null;
    }
    return null;
  }

  dynamic _nextLiveHashKeyAfter(Object? key) {
    if (key == null) {
      return _resolveNextLiveHashKey(_hashHead);
    }
    final liveLink = _hash[key];
    if (liveLink != null) {
      return _resolveNextLiveHashKey(liveLink.nextKey);
    }
    if (_deletedHashSuccessors.containsKey(key)) {
      return _resolveNextLiveHashKey(_deletedHashSuccessors[key]?.successor);
    }
    return null;
  }
}

final class _DeletedHashEntry extends LinkedListEntry<_DeletedHashEntry> {
  _DeletedHashEntry(this.key, this.successor);

  final Object? key;
  final Object? successor;
}

final class _HashEntry {
  _HashEntry(this.value, {this.previousKey});

  dynamic value;

  dynamic previousKey;
  dynamic nextKey;
}
