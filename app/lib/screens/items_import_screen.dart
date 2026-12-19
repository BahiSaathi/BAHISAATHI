import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/export/files.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../core/units.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

/// The most items one import can add; the server has the same limit.
const _maxItems = 200;

/// One row read from the PDF, as the owner may correct it.
class _Row {
  _Row(Map<String, dynamic> r)
      : name = TextEditingController(text: r['name'] as String),
        sale = TextEditingController(text: _rupees(r['sale_price_paise'])),
        purchase = TextEditingController(text: _rupees(r['purchase_price_paise'])),
        stock = TextEditingController(
          text: r['opening_stock_qty'] is String ? formatQuantity(decimalStringToMilli(r['opening_stock_qty'] as String)) : '',
        ),
        unit = kUnitOptions.contains(r['unit']) ? r['unit'] as String : '',
        exists = r['exists'] == true;

  static String _rupees(Object? paise) => paise is int ? formatPaiseAsRupees(paise) : '';

  final TextEditingController name;
  final TextEditingController sale;
  final TextEditingController purchase;
  final TextEditingController stock;
  String unit;

  /// Already in Items: left alone, so an import never changes a price.
  final bool exists;
  String? error;

  void dispose() {
    for (final c in [name, sale, purchase, stock]) {
      c.dispose();
    }
  }

  /// The row as the server takes it, or null with [error] set.
  Map<String, Object?>? validated() {
    error = null;
    final itemName = name.text.trim();
    int? money(TextEditingController c) {
      try {
        return parseRupeesToPaise(c.text);
      } on MoneyError {
        return null;
      }
    }

    final salePaise = money(sale);
    final purchasePaise = purchase.text.trim().isEmpty ? null : money(purchase);
    String? opening;
    if (stock.text.trim().isNotEmpty) {
      try {
        opening = milliToDecimalString(parseQuantityToMilli(stock.text));
      } on QuantityError {
        error = 'Stock sahi likhein, jaise 20 ya 2.5';
      }
    }
    if (purchase.text.trim().isNotEmpty && (purchasePaise == null || purchasePaise < 0)) {
      error = 'Purchase price sahi likhein, ya khaali chhodein';
    }
    if (salePaise == null || salePaise <= 0) error = 'Sale price likhein';
    if (itemName.isEmpty) error = 'Item ka naam likhein';
    if (itemName.length > 120) error = 'Naam 120 akshar se chhota rakhein';
    if (error != null) return null;
    return {
      'name': itemName,
      'unit': unit,
      'sale_price_paise': salePaise,
      'purchase_price_paise': purchasePaise,
      'opening_stock_qty': opening,
    };
  }
}

/// Items from a PDF list (D-075), owner only: choose the PDF, check and correct
/// every row it was read into, and only then add them all at once.
///
/// The reader only proposes (CLAUDE.md rule 1): nothing is saved until the owner
/// has seen the rows and said "Haan", and the server adds all of them or none.
class ItemsImportScreen extends StatefulWidget {
  const ItemsImportScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSaved,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final ValueChanged<int> onSaved;
  final VoidCallback onBack;

  @override
  State<ItemsImportScreen> createState() => _ItemsImportScreenState();
}

class _ItemsImportScreenState extends State<ItemsImportScreen> {
  List<_Row>? _rows;

  /// Rows beyond the limit that were left out of this import.
  int _more = 0;
  bool _reading = false;
  bool _saving = false;
  String? _error;

  /// The confirmed attempt, frozen: a retry after a lost answer sends the same
  /// key and times, so nothing is added twice.
  ({String items, String key, DateTime at, String date})? _pending;

  List<_Row> get _new => [for (final r in _rows ?? const <_Row>[]) if (!r.exists) r];

  @override
  void dispose() {
    _disposeRows();
    super.dispose();
  }

  void _disposeRows() {
    for (final r in _rows ?? const <_Row>[]) {
      r.dispose();
    }
  }

  static String _words(Object e) {
    if (e is! ApiException) return 'Internet dekh kar dobara koshish karein.';
    return switch (e.details['reason']) {
      'not_pdf' => 'Yeh PDF file nahi hai. Items ki list wali PDF chunein.',
      'llm_not_configured' => 'PDF padhne ki suvidha is server par chalu nahi hai. Items haath se jodein.',
      'llm_unavailable' => 'PDF abhi padhi nahi ja saki. Thodi der baad dobara koshish karein.',
      'duplicate' => 'Is naam ka item pehle se hai',
      _ => e.messageHi,
    };
  }

  Future<void> _pick() async {
    setState(() => _error = null);
    try {
      final pdf = await pickPdf();
      if (pdf == null || !mounted) return;
      if (pdf.length > kMaxImportPdfBytes) {
        setState(() => _error = 'PDF 5 MB se badi hai. Chhoti PDF chunein ya list ko do hisson mein baantein.');
        return;
      }
      setState(() => _reading = true);
      final read = await widget.ledgerRepository.readItemsPdf(widget.accessToken, pdf);
      if (!mounted) return;
      final rows = [for (final r in read['items'] as List) _Row(r as Map<String, dynamic>)];
      if (rows.isEmpty) {
        setState(() => _error = 'Is PDF mein items ki list nahi mili. Naam aur daam wali PDF chunein.');
        return;
      }
      setState(() {
        _disposeRows();
        _rows = rows;
        _more = read['more'] as int? ?? 0;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e is ApiException ? _words(e) : 'PDF padhi nahi ja saki. ${_words(e)}');
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  Future<void> _save() async {
    final rows = _new;
    final items = <Map<String, Object?>>[];
    final seen = <String>{};
    for (final r in rows) {
      final item = r.validated();
      if (item == null) continue;
      if (!seen.add((item['name'] as String).toLowerCase())) {
        r.error = 'Yeh naam is list mein do baar hai';
        continue;
      }
      items.add(item);
    }
    final wrong = rows.where((r) => r.error != null).length;
    setState(() => _error = wrong == 0 ? null : '$wrong item mein kami hai (laal rang mein). Bharein ya ✕ se hatayein.');
    if (wrong > 0 || items.isEmpty) return;

    if (!await _readBack(items) || !mounted) return;
    final text = items.toString();
    final pending = _pending?.items == text
        ? _pending!
        : (items: text, key: newIdempotencyKey(), at: DateTime.now(), date: businessDateNowIst());
    _pending = pending;
    setState(() => _saving = true);
    try {
      final count = await widget.ledgerRepository.importProducts(
        accessToken: widget.accessToken,
        items: items,
        occurredAt: pending.at,
        businessDate: pending.date,
        idempotencyKey: pending.key,
      );
      if (mounted) widget.onSaved(count);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e is ApiException
            ? 'Koi item nahi juda. ${_words(e)}'
            : '${_words(e)} Jo jud chuka hai woh dobara nahi judega.';
        // The server names the row it refused; every row sent was a new one.
        final at = e is ApiException ? e.details['row'] : null;
        if (at is int && at >= 0 && at < rows.length) rows[at].error = _words(e);
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _readBack(List<Map<String, Object?>> items) async {
    String line(Map<String, Object?> i) {
      final unit = i['unit'] as String;
      final opening = i['opening_stock_qty'] as String?;
      return '${i['name']} — ₹${formatPaiseAsRupees(i['sale_price_paise'] as int)}${unit.isEmpty ? '' : '/$unit'}'
          '${opening == null ? '' : ', stock ${formatQuantity(decimalStringToMilli(opening))}'}';
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('${items.length} items jodein?'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final i in items)
                Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(line(i))),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Nahi')),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text('Haan, ${items.length} items jodein'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded),
          tooltip: 'Back',
          onPressed: widget.onBack,
        ),
        title: const Text('PDF se items jodein'),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: rows == null ? _intro() : _review(rows)),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 0),
                child: Text(
                  _error!,
                  style: const TextStyle(fontSize: 16, color: BahiColors.moneyOut, fontWeight: FontWeight.w600),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(BahiSpacing.md),
              child: rows == null
                  ? BahiPill(
                      label: _reading ? 'PDF padh raha hoon…' : 'PDF chunein',
                      icon: Icons.picture_as_pdf_outlined,
                      style: BahiPillStyle.filled,
                      expand: true,
                      onPressed: _reading ? null : _pick,
                    )
                  : BahiPill(
                      label: _saving ? 'Jod raha hoon…' : '${_new.length} items jodein',
                      icon: Icons.check_rounded,
                      style: BahiPillStyle.filled,
                      expand: true,
                      onPressed: _saving || _new.isEmpty ? null : _save,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _intro() {
    const body = TextStyle(fontSize: 17, height: 1.45);
    return ListView(
      padding: const EdgeInsets.all(BahiSpacing.lg),
      children: [
        const Text('Items ki list wali PDF chunein', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
        const SizedBox(height: BahiSpacing.md),
        const Text(
          'PDF mein har item ka naam aur daam hona chahiye. Unit, purchase price aur stock bhi ho to '
          'woh bhi aa jaayenge. 5 MB tak, ek baar mein $_maxItems items.',
          style: body,
        ),
        const SizedBox(height: BahiSpacing.md),
        const Text(
          'Padhne ke baad poori list aapko dikhegi. Aap check karke "Haan" bolenge, tabhi kuch judega.',
          style: body,
        ),
        const SizedBox(height: BahiSpacing.md),
        const Text(
          'PDF padhne ke liye Google Gemini ko bheji jaati hai. BahiSaathi use apne paas nahi rakhta.',
          style: TextStyle(fontSize: 15, color: BahiColors.muted, height: 1.4),
        ),
        if (_reading) ...[const SizedBox(height: BahiSpacing.xl), const LinearProgressIndicator()],
      ],
    );
  }

  Widget _review(List<_Row> rows) {
    final existing = rows.length - _new.length;
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.md),
      itemCount: rows.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: BahiSpacing.sm),
            child: Text(
              'Har item check karein — PDF padhne mein galti ho sakti hai.'
              '${existing == 0 ? '' : ' $existing item pehle se hain, woh nahi badlenge.'}'
              '${_more == 0 ? '' : ' PDF ke $_more aur items yahan nahi aaye; unhe alag PDF se jodein.'}',
              style: const TextStyle(fontSize: 16, color: BahiColors.muted, height: 1.4),
            ),
          );
        }
        final row = rows[i - 1];
        return Padding(
          key: ObjectKey(row),
          padding: const EdgeInsets.only(bottom: BahiSpacing.sm + 4),
          child: row.exists ? _existing(row) : _editable(row),
        );
      },
    );
  }

  Widget _existing(_Row row) => Card(
        child: ListTile(
          title: Text(row.name.text, style: const TextStyle(fontSize: 17, color: BahiColors.muted)),
          trailing: const BahiChip('PEHLE SE HAI', color: BahiColors.muted),
        ),
      );

  Widget _editable(_Row row) {
    Widget field(TextEditingController c, String label, {bool number = true}) => TextField(
          controller: c,
          enabled: !_saving,
          keyboardType: number ? const TextInputType.numberWithOptions(decimal: true) : null,
          decoration: InputDecoration(labelText: label, isDense: true),
        );
    const gap = SizedBox(width: BahiSpacing.sm, height: BahiSpacing.sm);
    return Card(
      shape: row.error == null
          ? null
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: const BorderSide(color: BahiColors.moneyOut, width: 1.5),
            ),
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: field(row.name, 'Item ka naam', number: false)),
                IconButton(
                  tooltip: 'Yeh item mat jodein',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: _saving
                      ? null
                      : () => setState(() {
                            _rows!.remove(row);
                            // Its fields are still on screen until this frame is rebuilt.
                            WidgetsBinding.instance.addPostFrameCallback((_) => row.dispose());
                          }),
                ),
              ],
            ),
            gap,
            Row(
              children: [
                Expanded(child: field(row.sale, 'Sale price ₹')),
                gap,
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: row.unit,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Unit', isDense: true),
                    items: [
                      for (final u in kUnitOptions) DropdownMenuItem(value: u, child: Text(unitDisplayName(u))),
                    ],
                    onChanged: _saving ? null : (u) => setState(() => row.unit = u ?? ''),
                  ),
                ),
              ],
            ),
            gap,
            Row(
              children: [
                Expanded(child: field(row.purchase, 'Purchase price ₹')),
                gap,
                Expanded(child: field(row.stock, 'Stock')),
              ],
            ),
            if (row.error != null)
              Padding(
                padding: const EdgeInsets.only(top: BahiSpacing.sm),
                child: Text(
                  row.error!,
                  style: const TextStyle(color: BahiColors.moneyOut, fontWeight: FontWeight.w600),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
