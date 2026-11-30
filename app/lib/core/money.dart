/// Money. Integer paise only — the Dart-side mirror of
/// `backend/src/bahisaathi/core/money.py`.
///
/// CLAUDE.md rule 2: no floating point anywhere in a money path. Nothing in
/// this file ever touches `double`; a rupee string is parsed straight into
/// integer paise with string/int arithmetic, exactly the way
/// `parse_rupees_str` does it server-side, so the two sides round-trip
/// identically on the same input.
library;

/// Raised when a string cannot be treated as a rupee amount.
class MoneyError implements Exception {
  const MoneyError(this.message);
  final String message;

  @override
  String toString() => 'MoneyError: $message';
}

/// Parses a rupee string such as `"1234.50"` into integer paise.
///
/// Mirrors `parse_rupees_str` exactly: optional leading `-`, digits, an
/// optional `.` followed by decimal digits, commas stripped first (so
/// "1,234.50" is accepted the same way). **More than two decimal places is
/// rejected outright, never rounded** — this matches the server, which
/// raises `MoneyError` rather than rounding away a third decimal digit a
/// user didn't intend. A string with one or zero decimal digits is padded
/// to two ("500" -> 500.00, "500.5" -> 500.50) using only integer
/// arithmetic, so this never loses or invents precision the way parsing
/// through `double` would.
int parseRupeesToPaise(String text) {
  final cleaned = text.trim().replaceAll(',', '');
  if (cleaned.isEmpty) {
    throw const MoneyError('parseRupeesToPaise: empty');
  }
  final match = RegExp(r'^(-?)(\d+)(?:\.(\d+))?$').firstMatch(cleaned);
  if (match == null) {
    throw MoneyError('parseRupeesToPaise: cannot parse "$text"');
  }
  final isNegative = match.group(1) == '-';
  final wholeStr = match.group(2)!;
  final fracStr = match.group(3) ?? '';
  if (fracStr.length > 2) {
    throw MoneyError(
      'parseRupeesToPaise: more than 2 decimal places in "$text"',
    );
  }
  // Range-checked in BigInt before it becomes an int: a 64-bit int would wrap
  // silently ("1000000000000000000" rupees became a different, valid-looking
  // number of paise), and a longer string threw a FormatException that callers
  // catching only MoneyError never saw. The bound is the server's BIGINT.
  final paise = BigInt.parse(wholeStr) * BigInt.from(100) + BigInt.parse(fracStr.padRight(2, '0'));
  if (paise > _maxPaise) {
    throw MoneyError('parseRupeesToPaise: "$text" is larger than any amount the khata can hold');
  }
  final value = paise.toInt();
  return isNegative ? -value : value;
}

/// The server's `MAX_PAISE`: the largest PostgreSQL BIGINT. In a browser an int
/// is exact only up to 2^53 - 1 (about ₹90 lakh crore), so the web build stops
/// there rather than let a larger amount silently lose paise.
final BigInt _maxPaise = BigInt.parse(identical(0, 0.0) ? '9007199254740991' : '9223372036854775807');

/// Formats paise for display. Display only — never feed this back into a
/// calculation. Mirrors `format_rupees` exactly: integer division and
/// modulo only, never `/100.0`.
String formatPaiseAsRupees(int paise) {
  final sign = paise < 0 ? '-' : '';
  final magnitude = paise.abs();
  final whole = magnitude ~/ 100;
  final frac = magnitude % 100;
  return '$sign$whole.${frac.toString().padLeft(2, '0')}';
}
