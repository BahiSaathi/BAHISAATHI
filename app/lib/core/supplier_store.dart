import 'package:material_ui/material_ui.dart';

/// One row in the Parties screen's Suppliers tab. No supplier backend exists
/// yet, so this is in-memory only for this UI-only phase — mirrors
/// [CustomerSummary]'s shape (name/phone/balance) without touching the real
/// customer API.
class Supplier {
  const Supplier({
    required this.id,
    required this.name,
    this.phone,
    this.balancePaise = 0,
  });

  final String id;
  final String name;
  final String? phone;

  /// Positive: the shop owes the supplier. Negative: the supplier owes the
  /// shop (an advance/return credit).
  final int balancePaise;
}

/// Session-local Suppliers list (F4 moves suppliers to the server). In-memory only, and
/// [RecentActivityStore] — no new storage package in this phase.
class SupplierStore extends ChangeNotifier {
  final List<Supplier> _suppliers = [];
  int _nextId = 1;

  List<Supplier> get suppliers => List.unmodifiable(_suppliers);

  Supplier add({required String name, String? phone}) {
    final supplier = Supplier(id: '${_nextId++}', name: name, phone: phone);
    _suppliers.add(supplier);
    notifyListeners();
    return supplier;
  }
}
