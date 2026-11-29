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
  });

  /// A line the server stored, with the total it computed.
  factory SaleLine.fromRecord(SaleLineRecord record) => SaleLine(
        name: record.description,
        qtyMilli: decimalStringToMilli(record.qtyBase),
        unit: record.unit ?? '',
        ratePaise: record.unitPricePaise,
        serverAmountPaise: record.lineTotalPaise,
      );

  final String name;
  final int qtyMilli;
  final String unit;
  final int ratePaise;

  /// The server's line total, once saved. Before that the preview is
  /// computed locally with the server's own rounding rule (half-up at the
  /// line), but the stored figure always wins once it exists.
  final int? serverAmountPaise;

  int get amountPaise => serverAmountPaise ?? lineAmountPaise(qtyMilli, ratePaise);

  String get qtyText => formatQuantity(qtyMilli);

  String get qtyLabel => unit.isEmpty ? qtyText : '$qtyText $unit';

  SaleLineInput toInput() => SaleLineInput(
        description: name,
        qtyBase: milliToDecimalString(qtyMilli),
        unit: unit.isEmpty ? null : unit,
        unitPricePaise: ratePaise,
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
    this.discountPaise = 0,
    this.invoiceNo,
    this.lines = const [],
    this.method,
    this.note,
    required this.businessDate,
    required this.createdAt,
    required this.postedToLedger,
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
        postedToLedger: true,
      );

  final String id;
  final String kind;
  final String partyName;
  final int amountPaise;

  /// What was collected at the time — for a Sale, the part of the total
  /// that was not left as udhaar.
  final int receivedPaise;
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

  int get balancePaise => amountPaise - receivedPaise;

  /// A sale paid in full on the spot reads as a cash sale, as in the
  /// reference Daybook.
  bool get isCashSale => kind == 'SALE' && amountPaise > 0 && receivedPaise >= amountPaise;
}

/// Session-local record of entries created through the app that have no
/// server list to read from yet: payments and udhaar until the Daybook reads
/// the server ledger (F2), and the bill types with no backend at all.
/// Sales are NOT kept here — they are read from `GET /v1/sales`.
/// Deliberately in-memory only (no `hive`/`sqflite`): it resets on restart.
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
