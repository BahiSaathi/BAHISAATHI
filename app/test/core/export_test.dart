// D-074: what goes into the PDF, Excel and print files, and that the Excel file
// is a real one: unzipped and read back here, its checksums checked.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bahisaathi/core/api_client.dart';
import 'package:bahisaathi/core/business_profile_store.dart';
import 'package:bahisaathi/core/export/print_page.dart';
import 'package:bahisaathi/core/export/report.dart';
import 'package:bahisaathi/core/export/reports.dart';
import 'package:bahisaathi/core/export/xlsx.dart';
import 'package:bahisaathi/core/recent_activity_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Reads a zip from its central directory, checking every CRC against dart:io's gzip.
Map<String, String> unzip(Uint8List zip) {
  final d = ByteData.sublistView(zip);
  int u16(int at) => d.getUint16(at, Endian.little);
  int u32(int at) => d.getUint32(at, Endian.little);
  final end = zip.length - 22;
  expect(u32(end), 0x06054B50);
  final files = <String, String>{};
  var at = u32(end + 16);
  for (var i = 0; i < u16(end + 10); i++) {
    expect(u32(at), 0x02014B50);
    final size = u32(at + 24), nameLength = u16(at + 28), local = u32(at + 42);
    final name = ascii.decode(zip.sublist(at + 46, at + 46 + nameLength));
    expect(u32(local), 0x04034B50);
    expect(ascii.decode(zip.sublist(local + 30, local + 30 + nameLength)), name);
    final data = zip.sublist(local + 30 + nameLength, local + 30 + nameLength + size);
    final gz = Uint8List.fromList(gzip.encode(data));
    expect(u32(at + 16), ByteData.sublistView(gz).getUint32(gz.length - 8, Endian.little), reason: 'CRC of $name');
    files[name] = utf8.decode(data);
    at += 46 + nameLength;
  }
  expect(at, end, reason: 'nothing between the directory and its end record');
  return files;
}

const _billed = BusinessProfileRecord(
  version: 2, businessName: 'Gupta Kirana', phone1: '+919876543210', city: 'Pune', gstin: '27AAPFU0939F1ZV');

ActivityEntry _sale({int total = 11950, int received = 5000, BusinessProfileRecord? business = _billed}) => ActivityEntry(
      id: 's',
      kind: 'SALE',
      partyName: 'रमेश <शर्मा>',
      amountPaise: total,
      receivedPaise: received,
      invoiceNo: 'A-12',
      lines: const [
        SaleLine(name: 'आटा & दाल', qtyMilli: 1500, unit: 'kg', ratePaise: 5000, serverAmountPaise: 7500),
        SaleLine(name: '=1+1', qtyMilli: 3000, unit: '', ratePaise: 1500, serverAmountPaise: 4500),
      ],
      businessDate: '2026-12-20',
      createdAt: DateTime(2026, 12, 20, 17, 5),
      postedToLedger: true,
      business: business,
    );

ProductRecord _product({int? cost = 9000}) => ProductRecord(
      id: 'p', name: 'Aata', unit: 'kg', salePricePaise: 11050, purchasePricePaise: cost, lowStockQty: null,
      stockQty: '-2.500', isNegative: true, isLow: true, archived: false);

void main() {
  final today = BusinessProfileStore()..apply(const BusinessProfileRecord(version: 5, businessName: 'Naya Naam'));

  test('a bill: its own shop details, the server line totals, discount and balance', () {
    final r = invoiceReport(_sale(), today, accent: 0xFF112233);
    expect(r.shop, ['Gupta Kirana', 'Phone: 9876543210', 'Pune', 'GSTIN: 27AAPFU0939F1ZV']);
    expect(r.fileName, 'Bill-A-12');
    expect(r.info, contains('Date: 20-12-2026, 5:05 PM'));
    final p = r.toPrintable();
    expect(p['rows'], [
      ['1', 'आटा & दाल', '1.5', 'kg', '₹50.00', '₹75.00'],
      ['2', '=1+1', '3', '', '₹15.00', '₹45.00'],
    ]);
    expect(p['totals'], [
      ['Sub Total', '₹120.00'],
      ['Discount', '₹-0.50'],
      ['TOTAL', '₹119.50', 'strong'],
      ['Received', '₹50.00'],
      ['Balance', '₹69.50'],
    ]);
    expect(jsonEncode(p).toLowerCase(), isNot(contains('qr')), reason: 'the demo QR never reaches a customer');
  });

  test('an Excel file that opens: checksums, escaped Hindi, exact amounts, no formulas', () {
    final files = unzip(buildXlsx(invoiceReport(_sale(), today)));
    expect(files.keys, containsAll(['[Content_Types].xml', 'xl/workbook.xml', 'xl/styles.xml']));
    final sheet = files['xl/worksheets/sheet1.xml']!;
    expect(sheet, contains('आटा &amp; दाल'));
    expect(sheet, contains('रमेश &lt;शर्मा&gt;'));
    expect(sheet, contains('<v>75.00</v>'));
    expect(sheet, contains('<v>1.500</v>'));
    expect(sheet, contains('<v>-0.50</v>'));
    expect(sheet, contains('t="inlineStr"><is><t xml:space="preserve">=1+1</t>'));
    expect(sheet, isNot(contains('<f>')));
    // Amounts far past what a double can hold to the paisa.
    const huge = 9007199254740993;
    final big = unzip(buildXlsx(const Report(title: 'A/B', fileName: 'x', shop: [], totals: [ReportTotal('T', huge)])));
    expect(big['xl/worksheets/sheet1.xml'], contains('<v>90071992547409.93</v>'));
    expect(big['xl/workbook.xml'], contains('name="A B"'), reason: 'Excel refuses a slash in a sheet name');
  });

  test('a character Excel cannot hold is dropped, not written', () {
    final files = unzip(buildXlsx(const Report(title: 'T', fileName: 'x', shop: ['a\u0001b'])));
    expect(files['xl/worksheets/sheet1.xml'], contains('>ab<'));
  });

  test('the print page escapes what people typed', () {
    final page = printPage(invoiceReport(_sale(), today));
    expect(page, contains('रमेश &lt;शर्मा&gt;'));
    expect(page, isNot(contains('<शर्मा>')));
  });

  test('items: the purchase price is only in the owner\'s file; unknown is not zero', () {
    final owner = itemsReport([_product(), _product(cost: null)], today, isOwner: true);
    expect(owner.toPrintable()['rows'], [
      ['Aata', 'kg', '₹110.50', '₹90.00', '-2.5'],
      ['Aata', 'kg', '₹110.50', '—', '-2.5'],
    ]);
    final helper = itemsReport([_product()], today, isOwner: false);
    expect(helper.columns.map((c) => c.title), isNot(contains('Purchase Price')));
    expect(jsonEncode(helper.toPrintable()), isNot(contains('90.00')));
  });

  test('a daybook: the server totals, and a LOCAL bill marked as not counted', () {
    final local = ActivityEntry(
        id: 'l', kind: 'ESTIMATE', partyName: 'Ravi', amountPaise: 999, businessDate: '2026-12-20',
        createdAt: DateTime(2026, 12, 20, 9), postedToLedger: false);
    const summary = DashboardSummary(totalPaise: 11950, moneyInPaise: 5000, moneyOutPaise: 0);
    final r = daybookReport([_sale(), local], summary, today, date: '2026-12-20', truncated: true);
    expect(r.totals.map((t) => t.paise), [11950, 5000, 0]);
    expect(r.rows.last[1], 'ESTIMATE (LOCAL)');
    expect(r.notes.join(), allOf(contains('totals mein nahi jude'), contains('sabse nayi 2')));
    expect(daybookReport([_sale()], null, today, date: '2026-12-20').totals, isEmpty, reason: 'helper: no day totals');
  });

  test('a receipt for udhaar, and for a payment', () {
    final udhaar = receiptReport(_sale(total: 4000, received: 0), today);
    expect(udhaar.title, 'UDHAAR');
    expect(udhaar.notes, contains(startsWith('Balance is bill ke samay ka')));
    expect([for (final t in udhaar.totals) (t.label, t.paise)], [('Total', 4000), ('Received', 0), ('Balance', 4000)]);
    final payment = receiptReport(
        ActivityEntry(
            id: 'x', kind: 'PAYMENT_IN', partyName: 'Rahul', amountPaise: 4000, method: 'CASH',
            businessDate: '2026-12-20', createdAt: DateTime(2026, 12, 20, 9), postedToLedger: true),
        today);
    expect(payment.title, 'PAYMENT IN');
    expect(payment.info, containsAll(['Naam: Rahul', 'Tareeka: Cash']));
    expect(payment.totals, hasLength(1));
    expect(payment.notes.join(), isNot(contains('samay')));
    expect(payment.shop, ['Naya Naam']);
  });

  test('file names keep Hindi and lose what a file system refuses', () {
    expect(safeFileName('Bill-A/12: रमेश?'), 'Bill-A-12-रमेश');
    expect(safeFileName('///'), 'BahiSaathi');
  });
}
