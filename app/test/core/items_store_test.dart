import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/items_store.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('selling an unknown item adds it with negative stock, never blocks the sale', () {
    final store = ItemsStore();
    store.recordSale(const [SaleLine(name: 'Mustard Oil', qtyMilli: 3000, unit: 'l', ratePaise: 18000)]);

    final oil = store.findByName('mustard oil');
    expect(oil, isNotNull);
    expect(oil!.stockMilli, -3000);
    expect(oil.stockLabel, '-3  l');
    expect(oil.unit, 'l');
    expect(oil.salePricePaise, 18000);
    // Cost was never entered, so it stays unknown — not zero.
    expect(oil.purchasePricePaise, isNull);
  });

  test('selling a known item takes the quantity out of its stock, fractions included', () {
    final store = ItemsStore();
    store.add(name: 'Basmati Rice', salePricePaise: 11000, stockMilli: 10000, unit: 'kg');
    store.recordSale(const [SaleLine(name: 'basmati rice', qtyMilli: 4250, unit: 'kg', ratePaise: 11000)]);

    expect(store.items, hasLength(1));
    expect(store.findByName('Basmati Rice')!.stockMilli, 5750);
    expect(store.findByName('Basmati Rice')!.stockLabel, '5.75  kg');
  });

  test('a line total is exact integer paise, half-up at the line', () {
    const whole = SaleLine(name: 'Sugar', qtyMilli: 3000, unit: 'kg', ratePaise: 4550);
    expect(whole.amountPaise, 13650);
    // 0.125 x 4 paise = 0.5 -> 1 (half-up, as the server rounds).
    const half = SaleLine(name: 'Elaichi', qtyMilli: 125, unit: 'g', ratePaise: 4);
    expect(half.amountPaise, 1);
    expect(half.qtyLabel, '0.125 g');
  });

  test('a line sent to the server carries a 3-decimal quantity string', () {
    const line = SaleLine(name: 'Chawal', qtyMilli: 1500, unit: 'kg', ratePaise: 4000);
    expect(line.toInput().toJson(), {
      'description': 'Chawal',
      'qty_base': '1.500',
      'unit': 'kg',
      'unit_price_paise': 4000,
    });
    const noUnit = SaleLine(name: 'Pen', qtyMilli: 2000, unit: '', ratePaise: 1000);
    expect(noUnit.toInput().toJson()['unit'], isNull);
  });

  test('a sale entry is built from the server record, never recomputed', () {
    final record = SaleRecord.fromJson({
      'txn_id': 't1',
      'bill_number': 'B-12',
      'customer_id': null,
      'customer_name': null,
      'total_paise': 5999,
      'discount_paise': 1,
      'cash_paise': 5999,
      'digital_paise': 0,
      'credit_paise': 0,
      'settlement': 'CASH',
      'has_lines': true,
      'note': null,
      'occurred_at': '2026-11-28T10:00:00+00:00',
      'business_date': '2026-11-28',
      'recorded_at': '2026-11-28T10:00:01+00:00',
      'lines': [
        {
          'seq': 1,
          'description': 'Chawal',
          'qty_base': '1.500',
          'unit': 'kg',
          'unit_price_paise': 4000,
          // Deliberately not 1.5 x 4000: the server's figure must win.
          'line_total_paise': 6000,
        },
      ],
      'customer_balance_paise': null,
    });

    final entry = ActivityEntry.fromSale(record);
    expect(entry.invoiceNo, 'B-12');
    expect(entry.partyName, 'Cash sale');
    expect(entry.amountPaise, 5999);
    expect(entry.discountPaise, 1);
    expect(entry.isCashSale, isTrue);
    expect(entry.method, 'CASH');
    expect(entry.postedToLedger, isTrue);
    expect(entry.lines.single.qtyMilli, 1500);
    expect(entry.lines.single.amountPaise, 6000);
  });
}
