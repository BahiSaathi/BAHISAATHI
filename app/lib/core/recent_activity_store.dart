import 'package:material_ui/material_ui.dart';

/// One entry created this session, real or not. [kind] matches the
/// reference app's bill-type vocabulary (`'SALE'`, `'PAYMENT_IN'`,
/// `'SALE_RETURN'`, `'PURCHASE'`, `'PURCHASE_ORDER'`, `'PURCHASE_RETURN'`,
/// `'SALE_ORDER'`, `'QUOTATION'`, `'PAYMENT_OUT'`, `'EXPENSE'`,
/// `'DELIVERY_CHALLAN'`), not the backend's narrower ledger `kind` column.
class ActivityEntry {
  const ActivityEntry({
    required this.id,
    required this.kind,
    required this.partyName,
    required this.amountPaise,
    this.note,
    required this.businessDate,
    required this.createdAt,
    required this.postedToLedger,
  });

  final String id;
  final String kind;
  final String partyName;
  final int amountPaise;
  final String? note;
  final String businessDate;
  final DateTime createdAt;

  /// Whether this entry actually reached `recordUdhaar`/`recordPayment` —
  /// true only for Sale and Payment In. Every other bill type in the
  /// "Create New Bill" sheet is tracked here for Daybook/Sale Report but
  /// never touches the real accounts-receivable ledger.
  final bool postedToLedger;
}

/// Session-local record of every sale, payment and bill-type entry created
/// through the UI-only flows, for the Daybook and Sale Report screens to
/// read. Deliberately in-memory only (no `hive`/`sqflite`) — it resets on
/// app restart, matching the "UI first, backend later" scope of this phase.
/// A real Daybook/Sale Report backed by the server ledger is future work.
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
