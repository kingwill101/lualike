import 'dart:math' as math;
import 'dart:typed_data'; // Added for ByteData

import 'builtin_function.dart';
import 'logging/logger.dart';
import 'lua_error.dart';
import 'lua_string.dart';
import 'number.dart';
import 'runtime/lua_slot.dart';

/// Utility class for common number operations and conversions used throughout the stdlib
import 'number_limits.dart';
import 'value.dart';
import 'utils/platform_utils.dart' show isWeb;

class NumberUtils {
  NumberUtils._(); // Prevent instantiation

  static const int _frexpMantissaExponent = NumberLimits.doubleExponentBias - 1;
  static const int _subnormalFrexpScale = 54;

  /// Reusable scratch buffer for [doubleToRawBits].
  ///
  /// Allocating a fresh [ByteData] on every call was visible in the
  /// profiler, so this buffer is shared across all call sites.  It is
  /// safe because [doubleToRawBits] is effectively single-threaded in
  /// the Lua execution model.
  static final ByteData _doubleBitsScratch = ByteData(8);

  /// Reusable scratch buffer for [rawBitsToDouble].
  /// Same rationale as [_doubleBitsScratch].
  static final ByteData _doubleFromBitsScratch = ByteData(8);
  static bool _isBitwiseOperator(String op) => switch (op) {
    '&' || '|' || 'bxor' || '<<' || '>>' || '~' => true,
    _ => false,
  };

  static String _luaValueType(dynamic value) {
    return typeName(value);
  }

  static String? _metamethodTypeName(Value value) {
    final rawName = rawLuaSlot(value.getMetamethod('__name'));
    return switch (rawName) {
      final String stringName => stringName,
      final LuaString stringName => stringName.toString(),
      _ => null,
    };
  }

  static Never _throwNumericTypeError(String op, dynamic value) {
    final operation = _isBitwiseOperator(op)
        ? 'bitwise operation'
        : 'arithmetic';
    throw LuaError.typeError(
      'attempt to perform $operation on a ${_luaValueType(value)} value',
    );
  }

  /// Get type name for error messages
  static String typeName(dynamic value) {
    if (value is Value) {
      final metamethodName = _metamethodTypeName(value);
      if (metamethodName != null) {
        return metamethodName;
      }
      value = rawLuaSlot(value);
    }

    if (value case final Map<dynamic, dynamic> table) {
      final wrapped = Value.lookupCanonicalTableWrapper(table);
      if (wrapped != null) {
        final metamethodName = _metamethodTypeName(wrapped);
        if (metamethodName != null) {
          return metamethodName;
        }
      }
    }

    if (value == null) return 'nil';
    if (value is bool) return 'boolean';
    if (value is num || value is BigInt) return 'number';
    if (value is String || value is LuaString) return 'string';
    if (value is List || value is Map) return 'table';
    if (value is Function || value is BuiltinFunction) return 'function';
    final runtimeTypeName = value.runtimeType.toString();
    if (runtimeTypeName == 'LuaFile') return 'FILE*';
    if (runtimeTypeName == 'Box' || runtimeTypeName.startsWith('Box<')) {
      return 'light userdata';
    }
    return value.runtimeType.toString();
  }

  /// Validate that a value is a string or number, throwing appropriate error if not
  static void validateStringOrNumber(
    dynamic value,
    String context, [
    int? index,
  ]) {
    if (value is! String && value is! num && value is! LuaString) {
      final typeName = NumberUtils.typeName(value);
      if (index != null) {
        throw LuaError(
          "invalid value ($typeName) at index $index in table for '$context'",
        );
      } else {
        throw LuaError("invalid value ($typeName) for '$context'");
      }
    }
  }

  /// Extract and validate a number from a Lua slot with proper error handling.
  static dynamic getNumber(Object? value, String funcName, int argNum) {
    final raw = rawLuaSlot(value);
    if (raw is! num && raw is! BigInt) {
      throw LuaError.typeError(
        "bad argument #$argNum to '$funcName' (number expected, got ${typeName(raw)})",
      );
    }
    return raw;
  }

  /// Convert any numeric type to double
  static double toDouble(dynamic number) {
    if (number is String || number is LuaString) {
      number = LuaNumberParser.parse(number.toString());
    }
    if (number is BigInt) return number.toDouble();
    return (number as num).toDouble();
  }

  /// Returns the raw IEEE-754 bit pattern for a [double] as a [BigInt].
  ///
  /// Uses 32-bit halves instead of [ByteData.getUint64] so this works under
  /// dart2js, which does not implement the 64-bit typed-data accessors.
  ///
  /// The scratch buffer [_doubleBitsScratch] is reused across calls to avoid
  /// per-call [ByteData] allocation.  Callers that only need the bit pattern
  /// as a map key (not as a [BigInt]) should use
  /// [Interpreter._doubleToKey] instead, which returns a `(int, int)` record
  /// and avoids [BigInt.from] overhead entirely.
  static BigInt doubleToRawBits(double value) {
    final data = _doubleBitsScratch..setFloat64(0, value, Endian.big);
    final high = data.getUint32(0, Endian.big);
    final low = data.getUint32(4, Endian.big);
    return (BigInt.from(high) << 32) | BigInt.from(low);
  }

  /// Reconstructs a [double] from its raw IEEE-754 bit pattern.
  ///
  /// Reuses the scratch buffer [_doubleFromBitsScratch] across calls
  /// to avoid per-call [ByteData] allocation.
  static double rawBitsToDouble(BigInt bits) {
    final data = _doubleFromBitsScratch
      ..setUint32(0, (bits >> 32).toInt(), Endian.big)
      ..setUint32(4, (bits & BigInt.from(0xffffffff)).toInt(), Endian.big);
    return data.getFloat64(0, Endian.big);
  }

  /// Returns an exact power-of-two double when it is representable.
  static double powerOfTwo(int exponent) {
    if (exponent > NumberLimits.doubleMaxExponent) {
      return double.infinity;
    }
    if (exponent >= NumberLimits.doubleMinExponent) {
      return rawBitsToDouble(
        BigInt.from(exponent + NumberLimits.doubleExponentBias) <<
            NumberLimits.doubleStoredSignificandBits,
      );
    }
    if (exponent >= NumberLimits.doubleMinSubnormalExponent) {
      return rawBitsToDouble(
        BigInt.one << (exponent - NumberLimits.doubleMinSubnormalExponent),
      );
    }
    return 0.0;
  }

  /// Decomposes a number into a mantissa in [0.5, 1) and a binary exponent.
  static (double mantissa, int exponent) frexp(dynamic value) {
    final number = toDouble(value);
    if (number == 0.0 || !number.isFinite) {
      return (number, 0);
    }

    final bits = doubleToRawBits(number);
    final exponentBits =
        ((bits >> NumberLimits.doubleStoredSignificandBits) &
                BigInt.from(0x7ff))
            .toInt();

    if (exponentBits == 0) {
      final (mantissa, exponent) = frexp(
        number * powerOfTwo(_subnormalFrexpScale),
      );
      return (mantissa, exponent - _subnormalFrexpScale);
    }

    final fractionMask =
        (BigInt.one << NumberLimits.doubleStoredSignificandBits) - BigInt.one;
    final mantissaBits =
        (bits & fractionMask) |
        (BigInt.from(_frexpMantissaExponent) <<
            NumberLimits.doubleStoredSignificandBits);
    final mantissa = rawBitsToDouble(mantissaBits);
    return (
      number.isNegative ? -mantissa : mantissa,
      exponentBits - _frexpMantissaExponent,
    );
  }

  /// Multiplies a number by an integral power of two.
  static double ldexp(dynamic value, int exponent) {
    final number = toDouble(value);
    if (number == 0.0 || !number.isFinite || exponent == 0) {
      return number;
    }

    var result = number;
    var remainingExponent = exponent;

    while (remainingExponent > NumberLimits.doubleMaxExponent) {
      result *= powerOfTwo(NumberLimits.doubleMaxExponent);
      if (!result.isFinite) {
        return result;
      }
      remainingExponent -= NumberLimits.doubleMaxExponent;
    }

    while (remainingExponent < NumberLimits.doubleMinSubnormalExponent) {
      result *= powerOfTwo(NumberLimits.doubleMinSubnormalExponent);
      if (result == 0.0) {
        return result;
      }
      remainingExponent -= NumberLimits.doubleMinSubnormalExponent;
    }

    return result * powerOfTwo(remainingExponent);
  }

  /// Convert any numeric type to int (with overflow handling)
  static int toInt(dynamic number) {
    if (number is String || number is LuaString) {
      number = LuaNumberParser.parse(number.toString());
    }
    if (number is BigInt) return number.toInt();
    if (number is int) return number;
    return (number as num).toInt();
  }

  /// Convert any numeric type to BigInt
  static BigInt toBigInt(dynamic number) {
    if (number is String || number is LuaString) {
      number = LuaNumberParser.parse(number.toString());
    }
    if (number is BigInt) return number;
    if (number is int) return BigInt.from(number);
    return BigInt.from((number as num).toInt());
  }

  /// Convert double to BigInt safely, handling scientific notation
  static BigInt doubleToBigInt(double value) {
    final str = value.toStringAsFixed(0);
    if (str.contains('e') || str.contains('E')) {
      // Use LuaNumberParser for scientific notation
      final parsed = LuaNumberParser.parse(str);
      if (parsed is double) {
        throw FormatException('Cannot convert to BigInt');
      }
      return parsed is BigInt ? parsed : BigInt.from(parsed);
    }
    return BigInt.parse(str);
  }

  /// Check if a number is zero (works with int, double, BigInt)
  static bool isZero(dynamic number) {
    if (number is BigInt) return number == BigInt.zero;
    return (number as num) == 0;
  }

  /// Check if a number is finite (for doubles)
  static bool isFinite(dynamic number) {
    if (number is double) return number.isFinite;
    return true; // int and BigInt are always finite
  }

  /// Check if a number is an integer (no fractional part)
  static bool isInteger(dynamic number) {
    if (number is int || number is BigInt) return true;
    if (number is double) {
      return number.isFinite && number == number.truncateToDouble();
    }
    return false;
  }

  /// Check if a value is within the 64-bit signed integer range
  static bool isInIntegerRange(dynamic number) {
    if (number is int) return true; // Dart ints are always in range
    if (number is BigInt) {
      return number >= BigInt.from(NumberLimits.minInteger) &&
          number <= BigInt.from(NumberLimits.maxInteger);
    }
    if (number is double) {
      return number >= NumberLimits.minInteger.toDouble() &&
          number <= NumberLimits.maxInteger.toDouble();
    }
    return false;
  }

  /// Convert a number to integer if possible, respecting Lua's math.tointeger semantics
  static int? tryToInteger(dynamic value) {
    if (value is String || value is LuaString) {
      try {
        value = LuaNumberParser.parse(value.toString());
      } catch (_) {
        return null;
      }
    }

    if (value is int) {
      return value;
    } else if (value is BigInt) {
      if (value <= BigInt.from(NumberLimits.maxInteger) &&
          value >= BigInt.from(NumberLimits.minInteger)) {
        return value.toInt();
      }
      return null;
    } else if (value is double) {
      if (!value.isFinite) return null;

      // For values at the edge of double precision, we need to be more careful
      // Any double >= 2^63 (9223372036854775808.0) cannot be exactly represented as int64
      if (value >= 9223372036854775808.0 || value < -9223372036854775808.0) {
        return null;
      }

      final int intVal = value.toInt();

      // Check if the conversion is exact (no fractional part)
      if (intVal.toDouble() == value) {
        return intVal;
      }
      return null;
    }
    return null;
  }

  /// Convert a double result to the most appropriate numeric type (int or double)
  /// This is useful for functions like floor/ceil that may return integers
  static dynamic optimizeNumericResult(double result) {
    if (!result.isFinite) return result;

    try {
      // Try to convert to BigInt to avoid floating point precision issues
      final bigIntRes = doubleToBigInt(result);
      // Check if it fits in int64 range
      if (bigIntRes >= BigInt.from(NumberLimits.minInteger) &&
          bigIntRes <= BigInt.from(NumberLimits.maxInteger)) {
        final intRes = bigIntRes.toInt();
        // Verify the conversion is exact
        if (intRes.toDouble() == result) {
          return intRes;
        }
      }
    } catch (_) {
      // If BigInt conversion fails, fall through to return double
    }

    return result;
  }

  /// Perform unsigned comparison for math.ult
  static bool unsignedLessThan(dynamic m, dynamic n) {
    if (m is! int && m is! BigInt) {
      throw LuaError.typeError('math.ult first argument must be an integer');
    }
    if (n is! int && n is! BigInt) {
      throw LuaError.typeError('math.ult second argument must be an integer');
    }

    BigInt mb = m is BigInt ? m : BigInt.from(m as int);
    BigInt nb = n is BigInt ? n : BigInt.from(n as int);

    final BigInt mod = BigInt.one << NumberLimits.sizeInBits;
    if (mb.isNegative) mb += mod;
    if (nb.isNegative) nb += mod;

    return mb < nb;
  }

  /// Compare two numbers of any type
  static int compare(dynamic a, dynamic b) {
    // If both are integers (int or BigInt), use BigInt comparison to avoid precision loss
    if ((a is int || a is BigInt) && (b is int || b is BigInt)) {
      final bigA = toBigInt(a);
      final bigB = toBigInt(b);
      return bigA.compareTo(bigB);
    }

    // For mixed types or floating point, use double comparison
    final doubleA = toDouble(a);
    final doubleB = toDouble(b);
    return doubleA.compareTo(doubleB);
  }

  /// Check division by zero for any numeric type
  static void checkDivisionByZero(dynamic divisor, String funcName) {
    if (isZero(divisor)) {
      throw LuaError.typeError("bad argument to '$funcName' (zero)");
    }
  }

  /// Perform addition with 64-bit signed integer wrap-around semantics
  static dynamic add(dynamic a, dynamic b) {
    if ((a is int || a is BigInt) && (b is int || b is BigInt)) {
      // If either operand is BigInt, preserve BigInt type and don't wrap
      if (a is BigInt || b is BigInt) {
        final bigA = toBigInt(a);
        final bigB = toBigInt(b);
        return bigA + bigB;
      }

      // Both are regular int - Dart VM int arithmetic is already 64-bit
      // wrapping on native targets, so no BigInt round-trip needed.
      return (a as int) + (b as int);
    }

    // For mixed types or floating point, use double arithmetic
    return toDouble(a) + toDouble(b);
  }

  /// Perform subtraction with 64-bit signed integer wrap-around semantics
  static dynamic subtract(dynamic a, dynamic b) {
    if ((a is int || a is BigInt) && (b is int || b is BigInt)) {
      // If either operand is BigInt, preserve BigInt type and don't wrap
      if (a is BigInt || b is BigInt) {
        final bigA = toBigInt(a);
        final bigB = toBigInt(b);
        return bigA - bigB;
      }

      // Both are regular int - Dart VM int arithmetic is 64-bit wrapping on
      // native targets, so no BigInt round-trip needed for the common case.
      return (a as int) - (b as int);
    }

    // For mixed types or floating point, use double arithmetic
    return toDouble(a) - toDouble(b);
  }

  static final BigInt _mask64 = (BigInt.one << 64) - BigInt.one;

  /// Helper method to wrap BigInt results to 64-bit signed integer range
  static int _wrapToInt64(BigInt value) {
    // Apply 64-bit signed integer wrap-around
    final masked = value & _mask64;

    // Convert to signed 64-bit representation
    if (masked > BigInt.from(NumberLimits.maxInteger)) {
      // If result is > maxInt64, subtract 2^NumberLimits.sizeInBits to get the wrapped negative value
      final wrapped = masked - (BigInt.one << NumberLimits.sizeInBits);
      return wrapped.toInt();
    }

    return masked.toInt();
  }

  /// Perform right shift with proper 64-bit signed integer semantics
  static dynamic rightShift(dynamic a, dynamic shiftAmount) {
    if (!isWeb && a is int && shiftAmount is int) {
      if (shiftAmount <= -64 || shiftAmount >= 64) return 0;
      return shiftAmount < 0 ? a << -shiftAmount : a >>> shiftAmount;
    }
    final bigA = _validateAndConvertToInteger(a, op: '>>') & _mask64;
    final shiftBig = _validateAndConvertToInteger(shiftAmount, op: '>>');

    if (shiftBig.abs() >= BigInt.from(NumberLimits.sizeInBits)) {
      return 0;
    }

    final shift = shiftBig.toInt();
    final useBigInt = a is BigInt || shiftAmount is BigInt;

    // Handle negative shift by reversing operation
    if (shift < 0) {
      return leftShift(a, -shift);
    }

    // Handle large shifts (>= NumberLimits.sizeInBits bits)
    if (shift >= NumberLimits.sizeInBits) {
      return 0;
    }

    final result = bigA >> shift;
    if (useBigInt) {
      return result;
    }
    return _wrapToInt64(result);
  }

  /// Perform left shift with proper 64-bit signed integer wrap-around semantics
  static dynamic leftShift(dynamic a, dynamic shiftAmount) {
    if (!isWeb && a is int && shiftAmount is int) {
      if (shiftAmount <= -64 || shiftAmount >= 64) return 0;
      return shiftAmount < 0 ? a >>> -shiftAmount : a << shiftAmount;
    }
    final shiftBig = _validateAndConvertToInteger(shiftAmount, op: '<<');
    if (shiftBig.abs() >= BigInt.from(NumberLimits.sizeInBits)) {
      return 0;
    }
    final shift = shiftBig.toInt();
    final useBigInt = a is BigInt || shiftAmount is BigInt;

    // If operating on BigInt, preserve BigInt type
    if (a is BigInt) {
      final bigA = a;

      // Handle negative shift by reversing operation
      if (shift < 0) {
        return rightShift(a, -shift);
      }

      return (bigA << shift) & _mask64;
    }

    // For regular int, apply wrap-around semantics
    final bigA = _validateAndConvertToInteger(a, op: '<<');

    // Handle negative shift by reversing operation
    if (shift < 0) {
      return rightShift(a, -shift);
    }

    // Perform the shift with proper 64-bit wrap-around
    final result = bigA << shift;
    if (useBigInt) {
      return result & _mask64;
    }

    // Apply 64-bit signed integer wrap-around by masking and converting
    final masked = result & _mask64;

    // Convert to signed 64-bit representation
    if (masked > BigInt.from(NumberLimits.maxInteger)) {
      // If result is > maxInt64, subtract 2^NumberLimits.sizeInBits to get the wrapped negative value
      final wrapped = masked - (BigInt.one << NumberLimits.sizeInBits);
      return wrapped.toInt();
    }

    return masked.toInt();
  }

  /// Perform modulo operation following Lua semantics
  static dynamic fmod(dynamic x, dynamic y) {
    checkDivisionByZero(y, 'math.fmod');

    if (x is BigInt || y is BigInt) {
      final bigX = toBigInt(x);
      final bigY = toBigInt(y);
      return bigX - (bigX ~/ bigY) * bigY;
    }

    // For integers, use integer arithmetic to avoid precision loss
    if (x is int && y is int) {
      final quotient = x ~/ y; // truncated division
      return x - quotient * y;
    }

    // For floating point cases, use standard fmod behavior
    // Lua's fmod follows: fmod(x, y) = x - trunc(x/y) * y
    final dx = toDouble(x);
    final dy = toDouble(y);
    final quotient = dx / dy;
    final truncatedQuotient = quotient.truncateToDouble();
    return dx - truncatedQuotient * dy;
  }

  /// Get the absolute value of any numeric type
  static dynamic abs(dynamic number) {
    if (number is BigInt) return number.abs();
    return (number as num).abs();
  }

  /// Find maximum of two numbers
  static dynamic max(dynamic a, dynamic b) {
    return compare(a, b) >= 0 ? a : b;
  }

  /// Find minimum of two numbers
  static dynamic min(dynamic a, dynamic b) {
    return compare(a, b) <= 0 ? a : b;
  }

  /// Perform modf operation (split into integer and fractional parts)
  static (dynamic, double) modf(dynamic number) {
    if (number is int || number is BigInt) {
      return (number, 0.0);
    }

    final d = toDouble(number);
    if (d.isNaN) {
      return (double.nan, double.nan);
    }
    if (d.isInfinite) {
      return (d, 0.0);
    }

    final intPart = d.truncateToDouble();
    final fracPart = d - intPart;
    return (intPart, fracPart);
  }

  /// Perform multiplication with proper type handling
  static dynamic multiply(dynamic a, dynamic b) {
    if ((a is int || a is BigInt) && (b is int || b is BigInt)) {
      // If either operand is BigInt, preserve BigInt type
      if (a is BigInt || b is BigInt) {
        final bigA = toBigInt(a);
        final bigB = toBigInt(b);
        return bigA * bigB;
      }

      // Both are regular int - check for overflow
      final result = (a as int) * (b as int);
      return result;
    }

    // For mixed types or floating point, use double arithmetic
    return toDouble(a) * toDouble(b);
  }

  /// Perform division (always returns float)
  static double divide(dynamic a, dynamic b) {
    final f1 = toDouble(a);
    final f2 = toDouble(b);
    return f1 / f2;
  }

  /// Perform floor division
  static dynamic floorDivide(dynamic a, dynamic b) {
    // Check for division by zero for integer types
    if ((a is int || a is BigInt) && (b is int || b is BigInt) && isZero(b)) {
      throw LuaError('divide by zero');
    }

    if ((a is int || a is BigInt) && (b is int || b is BigInt)) {
      // Integer floor division
      if (a is BigInt || b is BigInt) {
        final bigA = toBigInt(a);
        final bigB = toBigInt(b);
        final div = bigA.toDouble() / bigB.toDouble();
        return (div.isInfinite || div.isNaN) ? div : div.floorToDouble();
      }

      // Both are regular integers
      final intA = a as int;
      final intB = b as int;
      final quotient = intA ~/ intB;
      final remainder = intA % intB;
      if (remainder != 0 && (intA < 0) != (intB < 0)) {
        return quotient - 1;
      } else {
        return quotient;
      }
    }

    // For floating point
    final f1 = toDouble(a);
    final f2 = toDouble(b);
    final div = f1 / f2;
    return (div.isInfinite || div.isNaN) ? div : div.floorToDouble();
  }

  /// Perform modulo operation with Lua semantics
  static dynamic modulo(dynamic a, dynamic b) {
    if ((a is int || a is BigInt) && (b is int || b is BigInt)) {
      // Lua semantics require integer modulo by zero to raise an error.
      // Floating-point modulo by zero is intentionally allowed below and
      // produces NaN (IEEE 754 behaviour). Do not unify the two branches.
      if (isZero(b)) {
        throw LuaError("attempt to perform 'n%0'");
      }
      if (a is BigInt || b is BigInt) {
        // BigInt modulo
        final bigA = toBigInt(a);
        final bigB = toBigInt(b);
        var div = bigA ~/ bigB;
        final differentSigns =
            (bigA.isNegative && !bigB.isNegative) ||
            (!bigA.isNegative && bigB.isNegative);
        if (differentSigns && bigA % bigB != BigInt.zero) {
          div -= BigInt.one;
        }
        return bigA - div * bigB;
      }

      // Regular int modulo
      final intA = a as int;
      final intB = b as int;
      var div = intA ~/ intB;
      if ((intA < 0) != (intB < 0) && intA % intB != 0) {
        div -= 1;
      }
      return intA - div * intB;
    }

    // Floating point modulo
    final f1 = toDouble(a);
    final f2 = toDouble(b);
    var rem = f1.remainder(f2);
    if (rem != 0 && ((f1 < 0 && f2 > 0) || (f1 > 0 && f2 < 0))) {
      rem += f2;
    }
    return rem;
  }

  /// Perform exponentiation (always returns float)
  static double exponentiate(dynamic a, dynamic b) {
    final f1 = toDouble(a);
    final f2 = toDouble(b);
    return math.pow(f1, f2).toDouble();
  }

  /// Convert a signed integer to its unsigned 64-bit representation
  /// This is used for formatting negative numbers as unsigned values (%u, %x, %o)
  static BigInt toUnsigned64(int value) {
    // Guard for non-finite values (can reach via dart2js type unsoundness where
    // Infinity is typed as int at runtime)
    if (!value.isFinite) {
      throw LuaError('number has no integer representation');
    }
    if (value >= 0) {
      return BigInt.from(value);
    }
    return (BigInt.one << NumberLimits.sizeInBits) + BigInt.from(value);
  }

  /// Perform bitwise AND with integer validation
  static dynamic bitwiseAnd(dynamic a, dynamic b) {
    if (!isWeb && a is int && b is int) return a & b;
    final bigA = _validateAndConvertToInteger(a, op: '&');
    final bigB = _validateAndConvertToInteger(b, op: '&');

    final result = bigA & bigB;

    // Return appropriate type
    if ((a is int && b is int) &&
        result >= BigInt.from(NumberLimits.minInteger) &&
        result <= BigInt.from(NumberLimits.maxInteger)) {
      return result.toInt();
    }
    return result;
  }

  /// Perform bitwise OR with integer validation
  static dynamic bitwiseOr(dynamic a, dynamic b) {
    if (!isWeb && a is int && b is int) return a | b;
    final bigA = _validateAndConvertToInteger(a, op: '|');
    final bigB = _validateAndConvertToInteger(b, op: '|');

    final result = bigA | bigB;

    // Return appropriate type
    if ((a is int && b is int) &&
        result >= BigInt.from(NumberLimits.minInteger) &&
        result <= BigInt.from(NumberLimits.maxInteger)) {
      return result.toInt();
    }
    return result;
  }

  /// Perform bitwise XOR with integer validation
  static dynamic bitwiseXor(dynamic a, dynamic b) {
    if (!isWeb && a is int && b is int) return a ^ b;
    final bigA = _validateAndConvertToInteger(a, op: 'bxor');
    final bigB = _validateAndConvertToInteger(b, op: 'bxor');

    final result = bigA ^ bigB;

    // Return appropriate type
    if ((a is int && b is int) &&
        result >= BigInt.from(NumberLimits.minInteger) &&
        result <= BigInt.from(NumberLimits.maxInteger)) {
      return result.toInt();
    }
    return result;
  }

  /// Perform bitwise NOT with integer validation
  static dynamic bitwiseNot(dynamic a) {
    if (!isWeb && a is int) return ~a;
    // Try to convert strings to numbers (Lua automatic conversion)
    if (a is String || a is LuaString) {
      try {
        a = LuaNumberParser.parse(a.toString());
      } catch (e) {
        _throwNumericTypeError('~', a);
      }
    }

    final bigA = _validateAndConvertToInteger(a, op: '~');
    final result = ~bigA;

    // Return appropriate type
    if (a is int &&
        result >= BigInt.from(NumberLimits.minInteger) &&
        result <= BigInt.from(NumberLimits.maxInteger)) {
      return result.toInt();
    }
    return result;
  }

  /// Helper method to validate and convert to integer for bitwise operations
  static BigInt _validateAndConvertToInteger(dynamic value, {String op = '&'}) {
    if (value is String || value is LuaString) {
      try {
        value = LuaNumberParser.parse(value.toString());
      } catch (_) {
        _throwNumericTypeError(op, value);
      }
    }
    if (value is BigInt) return value;
    if (value is int) return BigInt.from(value);
    if (value is double) {
      if (!value.isFinite) {
        if (value == double.infinity || value == double.negativeInfinity) {
          throw LuaError("number (field 'huge') has no integer representation");
        }
        throw LuaError("number has no integer representation");
      }
      if (value.floorToDouble() != value) {
        throw LuaError('number has no integer representation');
      }
      final BigInt bi;
      try {
        bi = BigInt.from(value);
      } on FormatException {
        throw LuaError('number has no integer representation');
      }
      if (bi < BigInt.from(NumberLimits.minInteger) ||
          bi > BigInt.from(NumberLimits.maxInteger)) {
        throw LuaError('number has no integer representation');
      }
      return bi;
    }
    _throwNumericTypeError(op, value);
  }

  /// Perform arithmetic operation with full Lua semantics including string conversion
  static dynamic performArithmetic(String op, dynamic r1, dynamic r2) {
    Logger.debugLazy(
      () =>
          'ARITH: START op=$op, r1=$r1 (${r1.runtimeType}), '
          'r2=$r2 (${r2.runtimeType})',
      category: 'NumberUtils',
    );

    // Try to convert strings to numbers (Lua automatic conversion)
    if (r1 is String || r1 is LuaString) {
      Logger.debugLazy(
        () => 'ARITH: r1 is String, parsing...',
        category: 'NumberUtils',
      );
      try {
        r1 = LuaNumberParser.parse(r1.toString());
        Logger.debugLazy(
          () => 'ARITH: r1 parsed to $r1 (${r1.runtimeType})',
          category: 'NumberUtils',
        );
      } catch (e) {
        Logger.warning(
          'ARITH: r1 parse error: $e',
          category: 'NumberUtils',
          error: e,
        );
        _throwNumericTypeError(op, r1);
      }
    }

    if (r2 is String || r2 is LuaString) {
      Logger.debugLazy(
        () => 'ARITH: r2 is String, parsing...',
        category: 'NumberUtils',
      );
      try {
        r2 = LuaNumberParser.parse(r2.toString());
        Logger.debugLazy(
          () => 'ARITH: r2 parsed to $r2 (${r2.runtimeType})',
          category: 'NumberUtils',
        );
      } catch (e) {
        Logger.warning(
          'ARITH: r2 parse error: $e',
          category: 'NumberUtils',
          error: e,
        );
        _throwNumericTypeError(op, r2);
      }
    }

    Logger.debugLazy(
      () =>
          'ARITH: after string parse, r1=$r1 (${r1.runtimeType}), '
          'r2=$r2 (${r2.runtimeType})',
      category: 'NumberUtils',
    );

    // Validate that we have numbers
    if (!((r1 is num || r1 is BigInt) && (r2 is num || r2 is BigInt))) {
      Logger.warning(
        'ARITH: type error, non-number values',
        category: 'NumberUtils',
      );
      _throwNumericTypeError(op, (r1 is! num && r1 is! BigInt) ? r1 : r2);
    }

    // Delegate all arithmetic operations to the appropriate methods
    dynamic result;
    try {
      switch (op) {
        case '+':
          result = add(r1, r2);
          break;
        case '-':
          result = subtract(r1, r2);
          break;
        case '*':
          result = multiply(r1, r2);
          break;
        case '/':
          result = divide(r1, r2);
          break;
        case '//':
          result = floorDivide(r1, r2);
          break;
        case '%':
          result = modulo(r1, r2);
          break;
        case '^':
          result = exponentiate(r1, r2);
          break;
        case '<<':
          result = leftShift(r1, r2);
          break;
        case '>>':
          result = rightShift(r1, r2);
          break;
        case '&':
          result = bitwiseAnd(r1, r2);
          break;
        case '|':
          result = bitwiseOr(r1, r2);
          break;
        case 'bxor':
          result = bitwiseXor(r1, r2);
          break;
        default:
          Logger.warning(
            'ARITH: unsupported operation: $op',
            category: 'NumberUtils',
          );
          throw LuaError.typeError('operation "$op" not supported');
      }
    } catch (e) {
      Logger.warning(
        'ARITH: operation failed: $e',
        category: 'NumberUtils',
        error: e,
      );
      rethrow;
    }

    Logger.debugLazy(
      () => 'ARITH: result: $result (${result.runtimeType})',
      category: 'NumberUtils',
    );
    return result;
  }

  /// Perform unary negation with Lua semantics including string conversion
  static dynamic negate(dynamic value) {
    // Try to convert strings to numbers (Lua automatic conversion)
    if (value is String || value is LuaString) {
      try {
        value = LuaNumberParser.parse(value.toString());
      } catch (e) {
        throw LuaError.typeError(
          "attempt to perform arithmetic on a string value",
        );
      }
    }

    if (value is BigInt) return -value;
    if (value is num) return -value;

    throw LuaError.typeError(
      'Unary negation not supported for type ${value.runtimeType}',
    );
  }

  /// Pack a 32-bit float to bytes with endianness
  static List<int> packFloat32(double value, Endian endian) {
    final data = ByteData(4);
    data.setFloat32(0, value, endian);
    return [for (int i = 0; i < 4; i++) data.getUint8(i)];
  }

  /// Pack a 64-bit double to bytes with endianness
  static List<int> packFloat64(double value, Endian endian) {
    final data = ByteData(8);
    data.setFloat64(0, value, endian);
    return [for (int i = 0; i < 8; i++) data.getUint8(i)];
  }

  /// Unpack a 32-bit float from bytes with endianness
  static double unpackFloat32(List<int> bytes, int offset, Endian endian) {
    final data = ByteData(4);
    for (int i = 0; i < 4; i++) {
      data.setUint8(i, bytes[offset + i]);
    }
    return data.getFloat32(0, endian);
  }

  /// Unpack a 64-bit double from bytes with endianness
  static double unpackFloat64(List<int> bytes, int offset, Endian endian) {
    final data = ByteData(8);
    for (int i = 0; i < 8; i++) {
      data.setUint8(i, bytes[offset + i]);
    }
    return data.getFloat64(0, endian);
  }
}
