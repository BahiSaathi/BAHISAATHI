import 'package:material_ui/material_ui.dart';

/// One row in the Items tab. No items/inventory backend exists yet
/// (confirmed against the 12-endpoint API surface), so this is purely a
/// local convenience — `new_sale_screen.dart` may use it to prefill a line
/// item's description/rate, but typing a brand-new description must always
/// work regardless of what's in here.
class Item {
  const Item({
    required this.id,
    required this.name,
    required this.ratePaise,
    required this.stockQty,
  });

  final String id;
  final String name;
  final int ratePaise;
  final int stockQty;

  Item copyWith({String? name, int? ratePaise, int? stockQty}) => Item(
        id: id,
        name: name ?? this.name,
        ratePaise: ratePaise ?? this.ratePaise,
        stockQty: stockQty ?? this.stockQty,
      );
}

/// Session-local Items list. In-memory only, per the owner's explicit
/// decision not to add a local-storage package in this UI-only phase.
class ItemsStore extends ChangeNotifier {
  final List<Item> _items = [];
  int _nextId = 1;

  List<Item> get items => List.unmodifiable(_items);

  Item add({required String name, required int ratePaise, required int stockQty}) {
    final item = Item(id: '${_nextId++}', name: name, ratePaise: ratePaise, stockQty: stockQty);
    _items.add(item);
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
}
