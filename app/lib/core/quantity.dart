/// Quantities. Integer milli-base-units on the device — the Dart-side mirror
/// of `backend/src/bahisaathi/core/quantity.py` (`NUMERIC(18,3)` there).
///
/// CLAUDE.md rule 2: no floating point anywhere in a quantity path. "1.5 kg"
/// is held as `1500`, parsed from the typed string with integer arithmetic
/// only, and sent to the server as the decimal string `"1.500"` — never as a
/// JSON number, which most clients decode to a double.
library;

/// Raised when a string cannot be treated as a quantity.
class QuantityError implements Exception {
  const QuantityError(this.message);
  final String message;

  @override
  String toString() => 'QuantityError: $message';
}

/// Milli-units per whole unit: three decimal places, as on the server.
const int kMilliPerUnit = 1000;

/// The server's `MAX_QTY` (`999999999999.999`) in milli-units.
const int kMaxQtyMilli = 999999999999999;

/// The largest `qtyMilli * ratePaise` that can still be rounded without
/// overflowing an int: 64-bit on the phone; in a browser an int is exact only up
/// to 2^53 - 1, so the web build refuses anything past that instead of rounding.
final int _maxProduct = kMaxExactInt - kMilliPerUnit;

/// True when compiled to JavaScript, where every number is a double.
const bool kIntsAreDoubles = identical(0, 0.0);

/// The largest int this platform holds exactly. Parsed, not written as a
/// literal: the JavaScript compiler rejects a 64-bit literal outright.
final int kMaxExactInt = kIntsAreDoubles ? 9007199254740991 : int.parse('9223372036854775807');

/// Parses `"2"`, `"1.5"` or `"0.250"` into milli-units.
///
/// More than three decimal places is rejected outright, never rounded — the
/// same rule as the server's `ensure_quantity`, so the two sides agree on
/// every input. Negative quantities are rejected unless [allowNegative]
/// (stock can go negative; a sold quantity cannot).
int parseQuantityToMilli(String text, {bool allowNegative = false}) {
  final cleaned = text.trim().replaceAll(',', '');
  final match = RegExp(r'^(-?)(\d+)(?:\.(\d*))?$').firstMatch(cleaned);
  if (match == null) {
    throw QuantityError('cannot parse "$text"');
  }
  final negative = match.group(1) == '-';
  if (negative && !allowNegative) {
    throw QuantityError('negative quantity "$text"');
  }
  final wholeStr = match.group(2)!;
  final fracStr = match.group(3) ?? '';
  if (fracStr.length > 3) {
    throw QuantityError('more than 3 decimal places in "$text"');
  }
  // 15 integer digits is NUMERIC(18,3)'s ceiling; checking the length first
  // keeps int.parse from ever seeing a number it would overflow on.
  final trimmedWhole = wholeStr.replaceFirst(RegExp(r'^0+(?=\d)'), '');
  if (trimmedWhole.length > 12) {
    throw QuantityError('quantity too large "$text"');
  }
  final milli = int.parse(trimmedWhole) * kMilliPerUnit +
      int.parse(fracStr.padRight(3, '0'));
  if (milli > kMaxQtyMilli) {
    throw QuantityError('quantity too large "$text"');
  }
  return negative ? -milli : milli;
}

/// The wire form: always exactly three decimals, e.g. `1500` -> `"1.500"`.
String milliToDecimalString(int milli) {
  final sign = milli < 0 ? '-' : '';
  final magnitude = milli.abs();
  final whole = magnitude ~/ kMilliPerUnit;
  final frac = magnitude % kMilliPerUnit;
  return '$sign$whole.${frac.toString().padLeft(3, '0')}';
}

/// Display form, trailing zeros dropped: `2000` -> `"2"`, `1500` -> `"1.5"`.
String formatQuantity(int milli) {
  final full = milliToDecimalString(milli);
  return full.replaceFirst(RegExp(r'\.?0+$'), '');
}

/// Parses the server's decimal string (`"1.500"`) back into milli-units.
int decimalStringToMilli(String text) =>
    parseQuantityToMilli(text, allowNegative: true);

/// `qty × rate`, rounded half-up to the paisa at the line — the same rule as
/// the server's `line_total_paise`, so the preview matches what is stored.
/// Throws [QuantityError] if the product would not fit in an int.
int lineAmountPaise(int qtyMilli, int ratePaise) {
  if (qtyMilli < 0 || ratePaise < 0) {
    throw const QuantityError('line amount needs a non-negative qty and rate');
  }
  if (qtyMilli != 0 && ratePaise > _maxProduct ~/ qtyMilli) {
    throw const QuantityError('line amount too large');
  }
  return (qtyMilli * ratePaise + kMilliPerUnit ~/ 2) ~/ kMilliPerUnit;
}
