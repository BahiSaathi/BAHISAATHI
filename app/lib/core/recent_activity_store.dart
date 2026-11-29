import 'package:material_ui/material_ui.dart';

import 'api_client.dart';
import 'quantity.dart';

/// One line on a bill. [qtyMilli] is integer milli-units (`1500` = 1.5), the
/// device's quantity convention — never a double. [unit] is a display label
/// only ("kg", "l", "pcs").
class SaleLine {
  const SaleLine({
    required this.name,
    required this.qtyMilli,
    required this.unit,
    required this.ratePaise,
    this.serverAmountPaise,
    this.productId,
  });

  /// A line the server stored, with the total it computed.
  factory SaleLine.fromRecord(SaleLineRecord record) => SaleLine(
        name: record.description,
        qtyMilli: decimalStringToMilli(record.qtyBase),
        unit: record.unit ?? '',
        ratePaise: record.unitPricePaise,
        serverAmountPaise: record.lineTotalPaise,
        productId: record.productId,
      );

  final String name;
  final int qtyMilli;
  final String unit;
  final int ratePaise;

  /// The server's line total, once saved. Before that the preview is
  /// computed locally with the server's own rounding rule (half-up at the
  /// line), but the stored figure always wins once it exists.
  final int? serverAmountPaise;

  /// The item this line sells, when picked from Items: selling it takes it out
  /// of stock on the server. Null for a typed, amount-only line (D-049).
  final String? productId;

  int get amountPaise => serverAmountPaise ?? lineAmountPaise(qtyMilli, ratePaise);

  String get qtyText => formatQuantity(qtyMilli);

  String get qtyLabel => unit.isEmpty ? qtyText : '$qtyText $unit';

  SaleLineInput toInput() => SaleLineInput(
        description: name,
        qtyBase: milliToDecimalString(qtyMilli),
        unit: unit.isEmpty ? null : unit,
        unitPricePaise: ratePaise,
        productId: productId,
      );
}

/// One entry shown in Bills / Daybook / an invoice. [kind] matches the
/// reference app's bill-type vocabulary (`'SALE'`, `'PAYMENT_IN'`,
/// `'SALE_RETURN'`, `'PURCHASE'`, …), not the backend's narrower ledger
/// `kind` column.
///
/// Sales are built from the server ([ActivityEntry.fromSale]); only the bill
/// types with no backend yet are created locally ([postedToLedger] false).
class ActivityEntry {
  const ActivityEntry({
    required this.id,
    required this.kind,
    required this.partyName,
    required this.amountPaise,
    this.receivedPaise = 0,
    this.paidOutPaise = 0,
    this.discountPaise = 0,
    this.invoiceNo,
    this.lines = const [],
    this.method,
    this.note,
    required this.businessDate,
    required this.createdAt,
    required this.postedToLedger,
    this.business,
  });

  /// A sale exactly as the server stored it: amounts, bill number and lines
  /// are the server's, never recomputed here.
  factory ActivityEntry.fromSale(SaleRecord sale) => ActivityEntry(
        id: sale.txnId,
        kind: 'SALE',
        partyName: sale.customerName ?? 'Cash sale',
        amountPaise: sale.totalPaise,
        receivedPaise: sale.receivedPaise,
        discountPaise: sale.discountPaise,
        invoiceNo: sale.billNumber,
        lines: [for (final l in sale.lines) SaleLine.fromRecord(l)],
        method: switch (sale.settlement) {
          'CASH' => 'CASH',
          'DIGITAL' => 'DIGITAL',
          _ => sale.cashPaise > 0
              ? 'CASH'
              : (sale.digitalPaise > 0 ? 'DIGITAL' : null),
        },
        note: sale.note,
        businessDate: sale.businessDate,
        createdAt: DateTime.parse(sale.occurredAt).toLocal(),
        business: sale.business,
        postedToLedger: true,
      );

  /// A Daybook entry exactly as the server reports it (`GET /v1/transactions`).
  /// [kind] keeps the server's value (`SALE`, `PAYMENT_IN`, `OPENING`), and
  /// what was received is the server's money-in figure, never recomputed.
  factory ActivityEntry.fromTransaction(TransactionRecord t) => ActivityEntry(
        id: t.txnId,
        kind: t.kind,
        // An expense has no party: its category stands in the name column (F5).
        partyName: t.partyName ?? t.expenseCategory ?? (t.kind == 'SALE' ? 'Cash sale' : '—'),
        amountPaise: t.totalPaise,
        receivedPaise: t.moneyInPaise,
        paidOutPaise: t.moneyOutPaise,
        invoiceNo: t.billNumber,
        method: t.method ??
            switch (t.settlement) {
              'CASH' => 'CASH',
              'DIGITAL' => 'DIGITAL',
              _ => null,
            },
        note: t.note,
        businessDate: t.businessDate,
        createdAt: DateTime.parse(t.occurredAt).toLocal(),
        postedToLedger: true,
      );

  final String id;
  final String kind;
  final String partyName;
  final int amountPaise;

  /// What was collected at the time — for a Sale, the part of the total
  /// that was not left as udhaar.
  final int receivedPaise;

  /// Money that actually left the shop for this entry (F4: what was paid now
  /// on a purchase, or a Payment Out) — the server's figure.
  final int paidOutPaise;
  final int discountPaise;

  /// The bill number the server allocated (e.g. `"A-12"`). Null for local
  /// bill types and for udhaar recorded before itemised bills existed.
  final String? invoiceNo;
  final List<SaleLine> lines;

  /// "CASH" / "DIGITAL", when money changed hands.
  final String? method;
  final String? note;
  final String businessDate;
  final DateTime createdAt;

  /// Whether this entry is a real server record. False only for the bill
  /// types in "Create New Bill" that have no backend yet — those are tracked
  /// locally for this session and never touch the real ledger.
  final bool postedToLedger;

  /// For a server sale: the business details it was issued under (F6), which
  /// its invoice prints. Null for anything else.
  final BusinessProfileRecord? business;

  int get balancePaise => amountPaise - receivedPaise;

  /// A sale paid in full on the spot reads as a cash sale, as in the
  /// reference Daybook.
  bool get isCashSale => kind == 'SALE' && amountPaise > 0 && receivedPaise >= amountPaise;
}

/// Session-local record of the bill types in "Create New Bill" that have no
/// backend yet (Sale Return, Purchase, Expense, …; F8) — they are shown with
/// a LOCAL chip and never touch the real ledger.
///
/// Nothing real is kept here: sales, udhaar, payments and opening balances
/// are read from the server (`GET /v1/transactions`, `GET /v1/sales`), so
/// they survive an app restart. Deliberately in-memory only (no
/// `hive`/`sqflite`): it resets on restart.
class RecentActivityStore extends ChangeNotifier {
  final List<ActivityEntry> _entries = [];

  List<ActivityEntry> get entries => List.unmodifiable(_entries);

  List<ActivityEntry> forBusinessDate(String businessDate) =>
      _entries.where((e) => e.businessDate == businessDate).toList();

  void add(ActivityEntry entry) {
    _entries.insert(0, entry);
    notifyListeners();
  }
}
