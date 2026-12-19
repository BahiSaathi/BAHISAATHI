/// What each export contains (D-074): the bill, the small receipt, the Sale
/// Report, the Daybook and the item list, from the records the screens show.
library;

import '../amount_words.dart';
import '../api_client.dart';
import '../business_date.dart';
import '../business_profile_store.dart';
import '../quantity.dart';
import '../recent_activity_store.dart';
import 'report.dart';

/// Human label for an entry's bill type, as the reference tags them.
String activityLabel(ActivityEntry e) {
  if (e.isCashSale) return 'CASH SALE';
  return switch (e.kind) {
    'SALE' => 'SALE',
    'PAYMENT_IN' => 'PAYMENT IN',
    'OPENING' => 'OPENING BALANCE',
    'PAYMENT_OUT' => 'PAYMENT OUT',
    'SALE_RETURN' => 'SALE RETURN',
    'SALE_ORDER' => 'SALE ORDER',
    'ESTIMATE' => 'ESTIMATE',
    'DELIVERY_CHALLAN' => 'DELIVERY CHALLAN',
    'PURCHASE' => 'PURCHASE',
    'PURCHASE_ORDER' => 'PURCHASE ORDER',
    'PURCHASE_RETURN' => 'PURCHASE RETURN',
    'EXPENSE' => 'EXPENSE',
    _ => e.kind,
  };
}

/// What an entry brought into the till, or null when it is not that kind.
int? entryMoneyIn(ActivityEntry e) => switch (e.kind) {
      'SALE' => e.receivedPaise,
      'PAYMENT_IN' => e.amountPaise,
      _ => null,
    };

/// What left it. A server purchase / Payment Out / expense: what was actually
/// paid (F4, F5); a LOCAL bill type, with no ledger behind it: its amount.
int? entryMoneyOut(ActivityEntry e) => switch (e.kind) {
      'PAYMENT_OUT' || 'PURCHASE' || 'EXPENSE' => e.postedToLedger ? e.paidOutPaise : e.amountPaise,
      _ => null,
    };

/// Still due on an entry. Sale: from the customer. Purchase (F4): to the supplier.
int entryBalance(ActivityEntry e) => switch (e.kind) {
      'SALE' => e.balancePaise,
      'PURCHASE' when e.postedToLedger => e.amountPaise - e.paidOutPaise,
      _ => 0,
    };

/// "2026-12-20" as a shop writes it, "20-12-2026".
String _day(String businessDate) => businessDate.split('-').reversed.join('-');

String _time(DateTime t) =>
    '${t.hour % 12 == 0 ? 12 : t.hour % 12}:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}';

List<String> _shop(BusinessProfileStore? profile, [BusinessProfileRecord? billed]) {
  final b = billed ?? profile?.record;
  final name = b?.businessName ?? profile?.name ?? '';
  final phone = BusinessProfileRecord.localPhone(b?.phone1);
  final address = b?.fullAddress ?? '';
  return [
    if (name.isNotEmpty) name,
    if (phone != null) 'Phone: $phone',
    if (address.isNotEmpty) address,
    if (b?.gstin != null) 'GSTIN: ${b!.gstin}',
    if (b?.licenceNo != null) 'License no.: ${b!.licenceNo}',
  ];
}

/// A bill keeps the balance of the day it was made; a later payment is in the khata.
const _balanceNote = 'Balance is bill ke samay ka hai; baad mein mila payment ismein nahi hai.';

/// The bill itself. Prints the shop details it was issued under (F6, D-052),
/// not today's. The on-screen paper's demo QR is deliberately not here: a
/// customer must never be handed a QR code that pays nobody.
Report invoiceReport(ActivityEntry e, BusinessProfileStore profile, {int accent = 0xFF333333}) {
  final subtotal = e.lines.fold<int>(0, (s, l) => s + l.amountPaise);
  final adjustments = e.amountPaise - subtotal;
  return Report(
    title: 'INVOICE',
    fileName: safeFileName('Bill-${e.invoiceNo ?? e.businessDate}'),
    accent: accent,
    shop: _shop(profile, e.business),
    info: [
      'Bill No.: ${e.invoiceNo ?? '-'}',
      'Date: ${_day(e.businessDate)}, ${_time(e.createdAt)}',
      'Bill to: ${e.partyName}',
    ],
    columns: const [
      ReportColumn('#', weight: 1),
      ReportColumn('Item', weight: 6),
      ReportColumn('Qty', kind: CellKind.quantity, weight: 2),
      ReportColumn('Unit', weight: 2),
      ReportColumn('Rate', kind: CellKind.money, weight: 3),
      ReportColumn('Amount', kind: CellKind.money, weight: 3),
    ],
    rows: [
      for (final (i, l) in e.lines.indexed) ['${i + 1}', l.name, l.qtyMilli, l.unit, l.ratePaise, l.amountPaise],
    ],
    totals: [
      ReportTotal('Sub Total', subtotal),
      if (adjustments != 0) ReportTotal(adjustments < 0 ? 'Discount' : 'Charges', adjustments),
      ReportTotal('TOTAL', e.amountPaise, strong: true),
      ReportTotal('Received', e.receivedPaise),
      if (e.balancePaise > 0) ReportTotal('Balance', e.balancePaise),
    ],
    notes: [
      'Amount in words: ${paiseInWords(e.amountPaise)}',
      if (e.balancePaise > 0) _balanceNote,
      'Thank you for your business',
    ],
  );
}

/// An entry with no item lines (udhaar, payment, purchase, opening balance).
Report receiptReport(ActivityEntry e, BusinessProfileStore profile) {
  final moneyIn = e.kind == 'SALE' ? e.receivedPaise : null;
  final paidOut = e.kind == 'PURCHASE' && e.postedToLedger ? e.paidOutPaise : null;
  final balance = entryBalance(e);
  final label = e.kind == 'SALE' && e.receivedPaise == 0 ? 'UDHAAR' : activityLabel(e);
  return Report(
    title: label,
    fileName: safeFileName('${label.toLowerCase()}-${e.invoiceNo ?? ''}-${e.partyName}-${e.businessDate}'),
    shop: _shop(profile, e.business),
    info: [
      if (e.invoiceNo != null) 'No.: ${e.invoiceNo}',
      'Date: ${_day(e.businessDate)}, ${_time(e.createdAt)}',
      e.kind == 'EXPENSE' ? 'Kharcha: ${e.partyName}' : 'Naam: ${e.partyName}',
      if (e.method != null) 'Tareeka: ${e.method == 'CASH' ? 'Cash' : 'UPI / Digital'}',
    ],
    totals: [
      ReportTotal('Total', e.amountPaise, strong: true),
      if (moneyIn != null) ReportTotal('Received', moneyIn),
      if (paidOut != null) ReportTotal('Paid', paidOut),
      if (balance > 0) ReportTotal('Balance', balance),
    ],
    notes: [
      if (e.note != null && e.note!.isNotEmpty) 'Vivaran: ${e.note}',
      'Amount in words: ${paiseInWords(e.amountPaise)}',
      if (balance > 0) _balanceNote,
      if (!e.postedToLedger) 'Yeh bill dukaan ke khate mein darj nahi hai.',
    ],
  );
}

/// The sales on screen. [newestOnly]: how many of the newest sales the server
/// sent, when there may be older ones; the file says so rather than pass for the
/// whole history.
Report salesReport(
  List<SaleRecord> sales,
  BusinessProfileStore? profile, {
  String? date,
  String search = '',
  int? newestOnly,
}) {
  final entries = [for (final s in sales) ActivityEntry.fromSale(s)];
  int sum(int Function(ActivityEntry) f) => entries.fold(0, (t, e) => t + f(e));
  final today = businessDateNowIst();
  return Report(
    title: 'Sale Report',
    fileName: safeFileName('Sale-Report-${date ?? today}'),
    shop: _shop(profile),
    info: [
      date == null ? 'Sabhi dates' : 'Date: ${_day(date)}',
      if (search.isNotEmpty) 'Party: "$search"',
      'Sales: ${entries.length}',
      'Report bani: ${_day(today)}',
    ],
    columns: const [
      ReportColumn('Date', weight: 3),
      ReportColumn('Bill No.', weight: 2),
      ReportColumn('Party', weight: 5),
      ReportColumn('Total', kind: CellKind.money, weight: 3),
      ReportColumn('Received', kind: CellKind.money, weight: 3),
      ReportColumn('Balance', kind: CellKind.money, weight: 3),
    ],
    rows: [
      for (final e in entries)
        [_day(e.businessDate), e.invoiceNo, e.partyName, e.amountPaise, e.receivedPaise, e.balancePaise],
    ],
    totals: [
      ReportTotal('Total sale', sum((e) => e.amountPaise), strong: true),
      ReportTotal('Received', sum((e) => e.receivedPaise)),
      ReportTotal('Balance', sum((e) => e.balancePaise)),
    ],
    notes: [
      'Balance bill ke din ka hai; baad mein mila payment Parties mein dikhta hai.',
      if (newestOnly != null)
        'Dhyan dein: yeh report sirf sabse nayi $newestOnly sales se bani hai. Purani ke liye date chunein.',
    ],
  );
}

/// One day's book. [summary] is the server's figure for the whole day; null for
/// a helper, whose book is their own entries only (D-053).
Report daybookReport(
  List<ActivityEntry> entries,
  DashboardSummary? summary,
  BusinessProfileStore? profile, {
  required String date,
  bool truncated = false,
}) {
  return Report(
    title: 'Daybook',
    fileName: safeFileName('Daybook-$date'),
    shop: _shop(profile),
    info: ['Date: ${_day(date)}', if (summary == null) 'Sirf meri entries', 'Entries: ${entries.length}'],
    columns: const [
      ReportColumn('Time', weight: 2),
      ReportColumn('Type', weight: 3),
      ReportColumn('Party', weight: 4),
      ReportColumn('Total', kind: CellKind.money, weight: 3),
      ReportColumn('Money In', kind: CellKind.money, weight: 3),
      ReportColumn('Money Out', kind: CellKind.money, weight: 3),
    ],
    rows: [
      for (final e in entries)
        [
          _time(e.createdAt),
          '${activityLabel(e)}${e.postedToLedger ? '' : ' (LOCAL)'}',
          e.partyName,
          e.amountPaise,
          entryMoneyIn(e),
          entryMoneyOut(e),
        ],
    ],
    totals: [
      if (summary != null) ...[
        ReportTotal('Sales', summary.totalPaise, strong: true),
        ReportTotal('Money In', summary.moneyInPaise),
        ReportTotal('Money Out', summary.moneyOutPaise),
      ],
    ],
    notes: [
      if (entries.any((e) => !e.postedToLedger)) 'LOCAL bill sirf is phone par hain; totals mein nahi jude.',
      if (truncated) 'Dhyan dein: din ki sirf sabse nayi ${entries.length} entries hain. Totals poore din ke hain.',
    ],
  );
}

/// The item list. The purchase price is the owner's alone (D-049): a helper's
/// file does not even have the column.
Report itemsReport(List<ProductRecord> items, BusinessProfileStore? profile, {required bool isOwner, String search = ''}) {
  final today = businessDateNowIst();
  return Report(
    title: 'Items',
    fileName: safeFileName('Items-$today'),
    shop: _shop(profile),
    info: [
      'Items: ${items.length}',
      if (search.isNotEmpty) 'Search: "$search"',
      'Date: ${_day(today)}',
    ],
    columns: [
      const ReportColumn('Item', weight: 6),
      const ReportColumn('Unit', weight: 2),
      const ReportColumn('Sale Price', kind: CellKind.money, weight: 3),
      if (isOwner) const ReportColumn('Purchase Price', kind: CellKind.money, weight: 3),
      const ReportColumn('Stock', kind: CellKind.quantity, weight: 2),
    ],
    rows: [
      for (final p in items)
        [
          p.name,
          p.unit,
          p.salePricePaise,
          if (isOwner) p.purchasePricePaise,
          decimalStringToMilli(p.stockQty),
        ],
    ],
  );
}
