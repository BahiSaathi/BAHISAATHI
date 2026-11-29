import 'package:material_ui/material_ui.dart';

import 'quantity.dart';
import 'recent_activity_store.dart';

/// Units offered when adding an item. Display labels only. '' means "no unit".
const List<String> kUnitOptions = ['', 'pcs', 'kg', 'g', 'l', 'ml', 'dozen', 'packet', 'box'];

String unitDisplayName(String unit) => unit.isEmpty ? 'No unit' : unit;

/// One row in the Items tab. No items/inventory backend exists yet
/// (confirmed against the 12-endpoint API surface), so this is purely a
/// local convenience — `new_sale_screen.dart` uses it to suggest a
/// description and rate, but typing a brand-new item always works, and a
/// sale of an unknown item adds it here, as the reference app does.
class Item {
  const Item({
    required this.id,
    required this.name,
    required this.salePricePaise,
    this.purchasePricePaise,
    required this.stockMilli,
    this.unit = '',
  });

  final String id;
  final String name;
  final int salePricePaise;

  /// Unknown until entered — shown as "—", never assumed to be zero.
  final int? purchasePricePaise;

  /// Stock in integer milli-units (`2500` = 2.5), never a double. Negative
  /// stock is allowed and shown in red (CLAUDE.md: negative stock is flagged,
  /// not blocked).
  final int stockMilli;
  final String unit;

  String get stockLabel =>
      unit.isEmpty ? formatQuantity(stockMilli) : '${formatQuantity(stockMilli)}  $unit';

  Item copyWith({
    String? name,
    int? salePricePaise,
    int? purchasePricePaise,
    bool clearPurchasePrice = false,
    int? stockMilli,
    String? unit,
  }) =>
      Item(
        id: id,
        name: name ?? this.name,
        salePricePaise: salePricePaise ?? this.salePricePaise,
        purchasePricePaise: clearPurchasePrice ? null : (purchasePricePaise ?? this.purchasePricePaise),
        stockMilli: stockMilli ?? this.stockMilli,
        unit: unit ?? this.unit,
      );
}

/// Session-local Items list. In-memory only, per the owner's explicit
/// decision not to add a local-storage package in this UI-only phase.
class ItemsStore extends ChangeNotifier {
  final List<Item> _items = [];
  int _nextId = 1;

  List<Item> get items => List.unmodifiable(_items);

  Item? findByName(String name) {
    final key = name.trim().toLowerCase();
    for (final item in _items) {
      if (item.name.toLowerCase() == key) return item;
    }
    return null;
  }

  Item add({
    required String name,
    required int salePricePaise,
    int? purchasePricePaise,
    required int stockMilli,
    String unit = '',
  }) {
    final item = Item(
      id: '${_nextId++}',
      name: name,
      salePricePaise: salePricePaise,
      purchasePricePaise: purchasePricePaise,
      stockMilli: stockMilli,
      unit: unit,
    );
    _items.insert(0, item);
    notifyListeners();
    return item;
  }

  void update(Item item) {
    final index = _items.indexWhere((i) => i.id == item.id);
    if (index == -1) return;
    _items[index] = item;
    notifyListeners();
  }

  void remove(String id) {
    _items.removeWhere((i) => i.id == id);
    notifyListeners();
  }

  /// Takes sold quantities out of stock, adding any item not seen before.
  void recordSale(List<SaleLine> lines) {
    for (final line in lines) {
      final existing = findByName(line.name);
      if (existing == null) {
        _items.insert(
          0,
          Item(
            id: '${_nextId++}',
            name: line.name,
            salePricePaise: line.ratePaise,
            stockMilli: -line.qtyMilli,
            unit: line.unit,
          ),
        );
      } else {
        final index = _items.indexOf(existing);
        _items[index] = existing.copyWith(stockMilli: existing.stockMilli - line.qtyMilli);
      }
    }
    notifyListeners();
  }
}
