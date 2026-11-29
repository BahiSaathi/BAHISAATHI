import 'package:bahisaathi/core/quantity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseQuantityToMilli', () {
    test('parses whole and fractional quantities with integer arithmetic only', () {
      expect(parseQuantityToMilli('2'), 2000);
      expect(parseQuantityToMilli('1.5'), 1500);
      expect(parseQuantityToMilli('0.250'), 250);
      expect(parseQuantityToMilli('0.001'), 1);
      expect(parseQuantityToMilli(' 12 '), 12000);
      expect(parseQuantityToMilli('2.'), 2000);
      expect(parseQuantityToMilli('999999999999.999'), kMaxQtyMilli);
    });

    test('rejects more than 3 decimals instead of rounding them away', () {
      expect(() => parseQuantityToMilli('1.2345'), throwsA(isA<QuantityError>()));
    });

    test('rejects junk, empty, and a negative sold quantity', () {
      for (final bad in ['', 'abc', '1.2.3', '1e3', 'NaN', '-1', '.5']) {
        expect(() => parseQuantityToMilli(bad), throwsA(isA<QuantityError>()), reason: bad);
      }
    });

    test('allows negative stock when asked to', () {
      expect(parseQuantityToMilli('-2.5', allowNegative: true), -2500);
    });

    test('rejects anything beyond NUMERIC(18,3)', () {
      expect(() => parseQuantityToMilli('1000000000000'), throwsA(isA<QuantityError>()));
      expect(() => parseQuantityToMilli('99999999999999999999999'), throwsA(isA<QuantityError>()));
    });
  });

  test('formats for the wire with exactly 3 decimals, and for display without zeros', () {
    expect(milliToDecimalString(1500), '1.500');
    expect(milliToDecimalString(2000), '2.000');
    expect(milliToDecimalString(1), '0.001');
    expect(milliToDecimalString(-2500), '-2.500');
    expect(formatQuantity(2000), '2');
    expect(formatQuantity(1500), '1.5');
    expect(formatQuantity(1250), '1.25');
    expect(formatQuantity(0), '0');
    expect(formatQuantity(-750), '-0.75');
    expect(decimalStringToMilli('1.500'), 1500);
  });

  // The same cases as the server's test_line_total_rounds_half_up_at_the_line,
  // so the on-screen preview and the stored figure always agree.
  for (final (qty, price, expected) in [
    (2000, 5000, 10000),
    (1500, 4000, 6000),
    (333, 100, 33), // 33.3 -> 33
    (125, 4, 1), // 0.5 -> 1: half rounds up, never to even
    (375, 4, 2), // 1.5 -> 2
    (625, 4, 3), // 2.5 -> 3 (banker's rounding would give 2)
    (1, 1, 0), // 0.001 -> 0
  ]) {
    test('lineAmountPaise($qty milli x $price) == $expected', () {
      expect(lineAmountPaise(qty, price), expected);
    });
  }

  test('lineAmountPaise refuses a product that would overflow, never wraps', () {
    expect(() => lineAmountPaise(kMaxQtyMilli, 9000000000000000000), throwsA(isA<QuantityError>()));
    expect(() => lineAmountPaise(-1, 100), throwsA(isA<QuantityError>()));
  });
}
