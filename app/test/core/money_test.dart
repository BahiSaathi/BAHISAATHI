// Plain unit tests for core/money.dart — the Dart-side mirror of
// `backend/src/bahisaathi/core/money.py`. No widgets, no network.

import 'package:bahisaathi/core/money.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseRupeesToPaise', () {
    test('a whole-rupee string', () {
      expect(parseRupeesToPaise('500'), 50000);
    });

    test('two decimal places', () {
      expect(parseRupeesToPaise('500.00'), 50000);
    });

    test('one decimal place is padded, not rejected', () {
      // Mirrors parse_rupees_str: 500.5 has one decimal digit, which is
      // allowed (<=2), and is treated as 500.50 exactly — no rounding
      // happens because there was nothing to round away.
      expect(parseRupeesToPaise('500.5'), 50050);
    });

    test('more than two decimal places is rejected, never rounded', () {
      // This is the one behaviour explicitly chosen to match the server:
      // parse_rupees_str raises MoneyError rather than rounding a third
      // decimal digit away, so this mirrors that rejection exactly.
      expect(() => parseRupeesToPaise('500.555'), throwsA(isA<MoneyError>()));
    });

    test('commas are stripped, like the server does', () {
      expect(parseRupeesToPaise('1,234.50'), 123450);
    });

    test('a negative amount', () {
      expect(parseRupeesToPaise('-100.00'), -10000);
    });

    test('whitespace is trimmed', () {
      expect(parseRupeesToPaise('  250  '), 25000);
    });

    test('an empty string is rejected', () {
      expect(() => parseRupeesToPaise(''), throwsA(isA<MoneyError>()));
      expect(() => parseRupeesToPaise('   '), throwsA(isA<MoneyError>()));
    });

    test('non-numeric input is rejected', () {
      expect(() => parseRupeesToPaise('abc'), throwsA(isA<MoneyError>()));
      expect(() => parseRupeesToPaise('12.34.56'), throwsA(isA<MoneyError>()));
      expect(() => parseRupeesToPaise('₹500'), throwsA(isA<MoneyError>()));
    });
  });

  group('parseRupeesToPaise range (independent review, F5)', () {
    test('the largest BIGINT amount is accepted exactly', () {
      expect(parseRupeesToPaise('92233720368547758.07'), 9223372036854775807);
    });

    test('one paisa more is refused, never wrapped', () {
      expect(() => parseRupeesToPaise('92233720368547758.08'), throwsA(isA<MoneyError>()));
    });

    test('amounts that used to wrap silently are refused', () {
      // Before the fix: "922337203685477581" became 20 paise and
      // "1000000000000000000" a different, valid-looking number.
      for (final text in ['922337203685477581', '1000000000000000000']) {
        expect(() => parseRupeesToPaise(text), throwsA(isA<MoneyError>()), reason: text);
      }
    });

    test('a very long number is a MoneyError, not a FormatException', () {
      expect(() => parseRupeesToPaise('99999999999999999999'), throwsA(isA<MoneyError>()));
    });
  });

  group('formatPaiseAsRupees', () {
    test('a whole amount', () {
      expect(formatPaiseAsRupees(50000), '500.00');
    });

    test('an amount with paise', () {
      expect(formatPaiseAsRupees(50050), '500.50');
    });

    test('a negative amount keeps the sign and pads paise', () {
      expect(formatPaiseAsRupees(-10005), '-100.05');
    });

    test('zero', () {
      expect(formatPaiseAsRupees(0), '0.00');
    });

    test('round-trips with parseRupeesToPaise for a 2-decimal amount', () {
      final paise = parseRupeesToPaise('1234.56');
      expect(formatPaiseAsRupees(paise), '1234.56');
    });
  });
}
