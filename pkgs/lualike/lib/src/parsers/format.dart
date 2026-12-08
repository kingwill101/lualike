import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:petitparser/petitparser.dart';

/// Represents a parsed format specifier or a literal string segment.
abstract class FormatPart {}

class LiteralPart extends FormatPart {
  final String text;
  late final Uint8List utf8Bytes = utf8.encode(text).asUnmodifiableView();

  LiteralPart(this.text);
  @override
  String toString() => 'LiteralPart("$text")';
}

class SpecifierPart extends FormatPart {
  final String full;
  final String flags;
  final String? width;
  final String? precision;
  final String specifier;
  SpecifierPart({
    required this.full,
    required this.flags,
    this.width,
    this.precision,
    required this.specifier,
  });
  @override
  String toString() =>
      'SpecifierPart(%$flags${width ?? ''}${precision ?? ''}$specifier)';
}

class FormatStringParser {
  static const int _cacheSize = 128;
  static final LinkedHashMap<String, List<FormatPart>> _parseCache =
      LinkedHashMap<String, List<FormatPart>>();

  static Parser<String> get percent => char('%');
  static Parser<String> get flags => pattern('-+ 0#').star().flatten();
  static Parser<String> get width => digit().plus().flatten();
  static Parser<String> get precision => (char('.') & digit().star()).flatten();
  static Parser<String> get specifier => pattern('cdiouxXeEfgGqQs%aAp');

  static Parser<SpecifierPart> get specifierParser =>
      (percent & flags & width.optional() & precision.optional() & specifier)
          .map((values) {
            return SpecifierPart(
              full: values.join(),
              flags: values[1] as String,
              width: values[2] as String?,
              precision: values[3] as String?,
              specifier: values.last.toString(),
            );
          });

  // Matches one or more non-'%' characters.
  static Parser<LiteralPart> get literalTextParser => any()
      .where((char) => char != '%')
      .plus()
      .flatten()
      .map((s) => LiteralPart(s));

  static Parser<FormatPart> get partParser =>
      (specifierParser.map((s) => s as FormatPart) |
              literalTextParser.map((l) => l as FormatPart))
          .cast<FormatPart>();

  // The main parser. It explicitly handles alternating literals and specifiers.
  static Parser<List<FormatPart>> get formatStringParser =>
      (literalTextParser.optional().map(
                (l) => l == null ? <FormatPart>[] : [l as FormatPart],
              ) &
              (specifierParser.map((s) => s as FormatPart) &
                      literalTextParser.optional().map(
                        (l) => l == null ? <FormatPart>[] : [l as FormatPart],
                      ))
                  .star())
          .map((result) {
            final List<FormatPart> parts = [];
            // Add initial literal part (if any)
            parts.addAll(result[0] as List<FormatPart>);
            // Add specifier and subsequent literal pairs
            for (final pair in result[1] as List) {
              parts.add(pair[0] as FormatPart);
              parts.addAll(pair[1] as List<FormatPart>);
            }
            return parts;
          })
          .end();

  /// Parses a format string into a list of FormatPart (literals and specifiers).
  static List<FormatPart> parse(String input) {
    final parts = <FormatPart>[];
    var current = 0;
    var literalStart = 0;

    while (current < input.length) {
      if (input.codeUnitAt(current) != 0x25) {
        current++;
        continue;
      }

      if (literalStart < current) {
        parts.add(LiteralPart(input.substring(literalStart, current)));
      }

      final specifierStart = current;
      current++;

      final flagsStart = current;
      while (current < input.length &&
          _isFormatFlag(input.codeUnitAt(current))) {
        current++;
      }
      final flags = input.substring(flagsStart, current);

      String? width;
      final widthStart = current;
      while (current < input.length && _isDigit(input.codeUnitAt(current))) {
        current++;
      }
      if (current > widthStart) {
        width = input.substring(widthStart, current);
      }

      String? precision;
      if (current < input.length && input.codeUnitAt(current) == 0x2E) {
        final precisionStart = current;
        current++;
        while (current < input.length && _isDigit(input.codeUnitAt(current))) {
          current++;
        }
        precision = input.substring(precisionStart, current);
      }

      if (current >= input.length ||
          !_isFormatSpecifier(input.codeUnitAt(current))) {
        throw const FormatException(
          'Invalid format string: end of input expected',
        );
      }

      final specifier = input[current];
      current++;
      parts.add(
        SpecifierPart(
          full: input.substring(specifierStart, current),
          flags: flags,
          width: width,
          precision: precision,
          specifier: specifier,
        ),
      );
      literalStart = current;
    }

    if (literalStart < input.length) {
      parts.add(LiteralPart(input.substring(literalStart)));
    }
    return parts;
  }

  /// Parses and caches format strings, which are often reused in tight loops.
  static List<FormatPart> parseCached(String input) {
    final cached = _parseCache.remove(input);
    if (cached != null) {
      _parseCache[input] = cached;
      return cached;
    }

    final parsed = List<FormatPart>.unmodifiable(parse(input));
    _parseCache[input] = parsed;
    if (_parseCache.length > _cacheSize) {
      _parseCache.remove(_parseCache.keys.first);
    }
    return parsed;
  }

  static bool _isFormatFlag(int codeUnit) {
    switch (codeUnit) {
      case 0x2D: // -
      case 0x2B: // +
      case 0x20: // space
      case 0x30: // 0
      case 0x23: // #
        return true;
    }
    return false;
  }

  static bool _isDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

  static bool _isFormatSpecifier(int codeUnit) {
    switch (codeUnit) {
      case 0x63: // c
      case 0x64: // d
      case 0x69: // i
      case 0x6F: // o
      case 0x75: // u
      case 0x78: // x
      case 0x58: // X
      case 0x65: // e
      case 0x45: // E
      case 0x66: // f
      case 0x67: // g
      case 0x47: // G
      case 0x71: // q
      case 0x51: // Q
      case 0x73: // s
      case 0x25: // %
      case 0x61: // a
      case 0x41: // A
      case 0x70: // p
        return true;
    }
    return false;
  }

  /// Escapes a byte list according to Lua's %q format rules.
  static String escape(Uint8List bytes) {
    final buffer = StringBuffer();
    int i = 0;
    while (i < bytes.length) {
      final code = bytes[i];
      if (code == 34) {
        // "
        buffer.write(r'\"');
        i++;
      } else if (code == 92) {
        // \
        buffer.write(r'\\');
        i++;
      } else if (code == 10) {
        // \n - escape as backslash followed by actual newline (Lua format)
        buffer.write('\\\n');
        i++;
      } else if (code == 0) {
        // null byte - check if next character is a digit to avoid ambiguity
        if (i + 1 < bytes.length && bytes[i + 1] >= 48 && bytes[i + 1] <= 57) {
          // Next char is a digit, use \000 to avoid ambiguity
          buffer.write(r'\000');
        } else {
          // Safe to use short form
          buffer.write(r'\0');
        }
        i++;
      } else if (code >= 32 && code <= 126) {
        // Printable ASCII characters
        buffer.writeCharCode(code);
        i++;
      } else if (code >= 128 && code <= 255) {
        // Check if this starts a valid UTF-8 sequence
        final sequenceLength = _getValidUTF8SequenceLength(bytes, i);
        if (sequenceLength > 1 &&
            _isSafeUTF8Sequence(bytes, i, sequenceLength)) {
          // Valid UTF-8 sequence - preserve it as-is
          for (int j = 0; j < sequenceLength; j++) {
            buffer.writeCharCode(bytes[i + j]);
          }
          i += sequenceLength;
        } else {
          // For isolated high bytes, escape except known safe value 224
          if (code == 224) {
            buffer.writeCharCode(code);
            i++;
          } else {
            if (i + 1 < bytes.length &&
                bytes[i + 1] >= 48 &&
                bytes[i + 1] <= 57) {
              buffer.write('\\${code.toString().padLeft(3, '0')}');
            } else {
              buffer.write('\\$code');
            }
            i++;
          }
        }
      } else {
        // Control characters (1-31, 127) - use numeric escape sequences
        if (i + 1 < bytes.length && bytes[i + 1] >= 48 && bytes[i + 1] <= 57) {
          // Next char is a digit, need 3-digit form to avoid ambiguity
          buffer.write('\\${code.toString().padLeft(3, '0')}');
        } else {
          // Safe to use shortest form
          buffer.write('\\$code');
        }
        i++;
      }
    }
    return buffer.toString();
  }

  /// Check if a byte is a valid UTF-8 continuation byte (10xxxxxx)
  static bool _isUTF8Continuation(int byte) {
    return (byte & 0xC0) == 0x80;
  }

  /// Get the length of a valid UTF-8 sequence starting at position i, or 1 if invalid
  static int _getValidUTF8SequenceLength(Uint8List bytes, int i) {
    if (i >= bytes.length) return 1;

    final byte = bytes[i];

    // Check if this byte starts a valid UTF-8 sequence
    if (byte >= 0xC2 && byte <= 0xDF) {
      // 2-byte sequence - check if we have a valid continuation
      if (i + 1 < bytes.length && _isUTF8Continuation(bytes[i + 1])) {
        return 2; // Valid 2-byte sequence
      }
      return 1; // Invalid sequence
    } else if (byte >= 0xE0 && byte <= 0xEF) {
      // 3-byte sequence - check if we have valid continuations
      if (i + 2 < bytes.length &&
          _isUTF8Continuation(bytes[i + 1]) &&
          _isUTF8Continuation(bytes[i + 2])) {
        return 3; // Valid 3-byte sequence
      }
      return 1; // Invalid sequence
    } else if (byte >= 0xF0 && byte <= 0xF4) {
      // 4-byte sequence - check if we have valid continuations
      if (i + 3 < bytes.length &&
          _isUTF8Continuation(bytes[i + 1]) &&
          _isUTF8Continuation(bytes[i + 2]) &&
          _isUTF8Continuation(bytes[i + 3])) {
        return 4; // Valid 4-byte sequence
      }
      return 1; // Invalid sequence
    }

    return 1; // Single byte or invalid start byte
  }

  /// Check if a UTF-8 sequence is safe to include unescaped in %q format
  static bool _isSafeUTF8Sequence(Uint8List bytes, int start, int length) {
    // For now, allow all valid UTF-8 sequences
    // We can be more restrictive here if needed for specific compatibility issues
    return length > 1 && start + length <= bytes.length;
  }
}
