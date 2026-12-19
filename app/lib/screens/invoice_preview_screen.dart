import 'package:material_ui/material_ui.dart';

import '../core/amount_words.dart';
import '../core/api_client.dart';
import '../core/business_profile_store.dart';
import '../core/export/report.dart';
import '../core/export/reports.dart';
import '../core/money.dart';
import '../core/quantity.dart';
import '../core/recent_activity_store.dart';
import '../theme/app_theme.dart';
import '../widgets/export_sheet.dart';
import '../widgets/ui_kit.dart';

/// Invoice accent swatches — the app's own palette plus neutrals, never a
/// second brand. moneyOut red is deliberately absent: on an invoice it
/// would read as "money owed", which this colour means everywhere else.
const List<Color> kInvoiceSwatches = [
  BahiColors.brand,
  BahiColors.moneyIn,
  Color(0xFF55636F),
  BahiColors.ink,
  Color(0xFF2F4F6F),
  BahiColors.attention,
];

enum _Template { editorial, paperMinimal, boldHeader }

const _templateNames = {
  _Template.editorial: 'Editorial',
  _Template.paperMinimal: 'Paper Minimal',
  _Template.boldHeader: 'Bold Header',
};

/// The saved sale as a printable invoice, as in the reference: template
/// name, colour swatches, the paper itself (swipe or use the arrows to
/// change template), and Share / Add New Sale underneath.
///
/// Share and Print make a PDF of the bill (D-074) in the chosen colour. A logo,
/// payment QR and bank details have no backing implementation yet — each of
/// those controls says so when tapped, and none of them is in the PDF.
class InvoicePreviewScreen extends StatefulWidget {
  const InvoicePreviewScreen({
    super.key,
    required this.entry,
    required this.profile,
    required this.onDone,
    required this.onNewSale,
    this.onBusinessDetails,
  });

  final ActivityEntry entry;

  /// The shop's current details — printed only on an entry that carries none
  /// of its own. A server sale prints [ActivityEntry.business], the version it
  /// was issued under (F6, D-052).
  final BusinessProfileStore profile;
  final VoidCallback onDone;
  final VoidCallback onNewSale;

  /// Opens Business Details; null hides the button.
  final VoidCallback? onBusinessDetails;

  @override
  State<InvoicePreviewScreen> createState() => _InvoicePreviewScreenState();
}

class _InvoicePreviewScreenState extends State<InvoicePreviewScreen> {
  final _pages = PageController();
  int _page = 0;
  Color _accent = kInvoiceSwatches.first;

  @override
  void initState() {
    super.initState();
    widget.profile.addListener(_onProfile);
  }

  @override
  void dispose() {
    widget.profile.removeListener(_onProfile);
    _pages.dispose();
    super.dispose();
  }

  void _onProfile() => setState(() {});

  void _goTo(int page) {
    _pages.animateToPage(page, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
  }

  /// The bill as plain text for WhatsApp / SMS (Android's own share sheet).
  String _invoiceText() {
    final e = widget.entry;
    // The shop as this bill was issued (F6), like the bill itself.
    final name = e.business?.businessName ?? widget.profile.name;
    final shop = name.isEmpty ? 'BahiSaathi' : name;
    final b = StringBuffer('*$shop*\n');
    if (e.invoiceNo != null) b.writeln('Bill: ${e.invoiceNo}');
    b.writeln('Date: ${e.businessDate}');
    if (e.partyName.isNotEmpty) b.writeln('Customer: ${e.partyName}');
    b.writeln('');
    for (final l in e.lines) {
      b.writeln('${l.name}  ${l.qtyLabel} x ₹${formatPaiseAsRupees(l.ratePaise)} = ₹${formatPaiseAsRupees(l.amountPaise)}');
    }
    b.writeln('');
    b.writeln('Total: ₹${formatPaiseAsRupees(e.amountPaise)}');
    b.writeln('Received: ₹${formatPaiseAsRupees(e.receivedPaise)}');
    if (e.balancePaise > 0) b.writeln('Balance: ₹${formatPaiseAsRupees(e.balancePaise)}');
    b.write('\nDhanyavaad! — BahiSaathi');
    return b.toString();
  }

  Report _report() => invoiceReport(widget.entry, widget.profile, accent: _accent.toARGB32());

  @override
  Widget build(BuildContext context) {
    final templates = _Template.values;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new_rounded), tooltip: 'Back', onPressed: widget.onDone),
        title: Text('Invoice #${widget.entry.invoiceNo ?? '-'}'),
        actions: [
          if (widget.onBusinessDetails != null)
            IconButton(
              icon: const Icon(Icons.edit_outlined),
              tooltip: 'Business details',
              onPressed: widget.onBusinessDetails,
            ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, 0, BahiSpacing.lg, BahiSpacing.sm),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Text(
                _templateNames[templates[_page]]!,
                key: ValueKey(_page),
                style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
              ),
            ),
          ),
          SizedBox(
            height: 60,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.lg),
              itemCount: kInvoiceSwatches.length,
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (context, i) {
                final color = kInvoiceSwatches[i];
                final selected = color == _accent;
                return GestureDetector(
                  onTap: () => setState(() => _accent = color),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 50,
                    height: 50,
                    padding: EdgeInsets.all(selected ? 3 : 0),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: selected ? Border.all(color: BahiColors.ink, width: 2.5) : null,
                    ),
                    child: DecoratedBox(
                      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                      child: selected ? const Icon(Icons.check, color: Colors.white) : null,
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: BahiSpacing.sm),
          Expanded(
            child: Stack(
              children: [
                PageView.builder(
                  controller: _pages,
                  itemCount: templates.length,
                  onPageChanged: (p) => setState(() => _page = p),
                  itemBuilder: (context, i) => Padding(
                    padding: const EdgeInsets.symmetric(horizontal: BahiSpacing.md),
                    child: _InvoicePaper(
                      template: templates[i],
                      accent: _accent,
                      entry: widget.entry,
                      profile: widget.profile,
                    ),
                  ),
                ),
                if (_page > 0)
                  Positioned(
                    left: 2,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: BahiCircleButton(
                        icon: Icons.chevron_left,
                        tooltip: 'Pichhla design',
                        onPressed: () => _goTo(_page - 1),
                      ),
                    ),
                  ),
                if (_page < templates.length - 1)
                  Positioned(
                    right: 2,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: BahiCircleButton(
                        icon: Icons.chevron_right,
                        tooltip: 'Agla design',
                        onPressed: () => _goTo(_page + 1),
                      ),
                    ),
                  ),
                Positioned(
                  right: BahiSpacing.lg,
                  bottom: BahiSpacing.md,
                  child: BahiCircleButton(
                    icon: Icons.print_outlined,
                    tooltip: 'Print',
                    size: 64,
                    color: Colors.white,
                    background: BahiColors.ink,
                    onPressed: () => printReportNow(context, _report()),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.md, BahiSpacing.md, 0),
            child: Row(
              children: [
                Expanded(
                  child: BahiPill(
                    label: 'Share invoice',
                    icon: Icons.ios_share_rounded,
                    expand: true,
                    onPressed: () => exportReport(context, _report(), text: _invoiceText()),
                  ),
                ),
                const SizedBox(width: BahiSpacing.md),
                Expanded(
                  child: BahiPill(
                    label: 'Add New Sale',
                    icon: Icons.mic_none_rounded,
                    style: BahiPillStyle.filled,
                    expand: true,
                    onPressed: widget.onNewSale,
                  ),
                ),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: BahiSpacing.md),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < templates.length; i++)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      width: i == _page ? 26 : 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: i == _page ? BahiColors.ink : BahiColors.cardBorder,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _two(int n) => n.toString().padLeft(2, '0');

String _stamp(DateTime t) {
  final hour12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final ampm = t.hour < 12 ? 'AM' : 'PM';
  return '${_two(t.day)}-${_two(t.month)}-${t.year}, $hour12:${_two(t.minute)} $ampm';
}

class _InvoicePaper extends StatelessWidget {
  const _InvoicePaper({
    required this.template,
    required this.accent,
    required this.entry,
    required this.profile,
  });

  final _Template template;
  final Color accent;
  final ActivityEntry entry;
  final BusinessProfileStore profile;

  @override
  Widget build(BuildContext context) {
    const small = TextStyle(fontSize: 11, color: BahiColors.muted, letterSpacing: 0.6);
    const body = TextStyle(fontSize: 12.5, color: BahiColors.ink);
    // The bill's own details if it has them (a server sale, F6); otherwise today's.
    final business = entry.business ?? profile.record;
    final name = business?.businessName ?? (profile.name.isEmpty ? 'Your shop' : profile.name);
    final phone = BusinessProfileRecord.localPhone(business?.phone1);
    final address = business?.fullAddress ?? '';
    final gstin = business?.gstin;
    final licence = business?.licenceNo;
    final lines = entry.lines;
    final subtotal = lines.fold<int>(0, (s, l) => s + l.amountPaise);
    final adjustments = entry.amountPaise - subtotal;
    final qtyTotal = formatQuantity(lines.fold<int>(0, (s, l) => s + l.qtyMilli));
    final centered = template == _Template.editorial;

    Widget rule() => Divider(height: 18, thickness: 1, color: accent.withValues(alpha: 0.5));

    Widget amountRow(String label, String value, {bool strong = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            children: [
              const Spacer(flex: 5),
              Expanded(
                flex: 6,
                child: Text(label, style: strong ? body.copyWith(color: accent, fontWeight: FontWeight.w600) : body),
              ),
              Text(value, style: strong ? body.copyWith(color: accent, fontWeight: FontWeight.w700) : body),
            ],
          ),
        );

    final header = Column(
      crossAxisAlignment: centered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: () => showComingSoon(context, 'Logo lagana'),
          child: Container(
            width: 46,
            height: 46,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: template == _Template.boldHeader ? Colors.white70 : BahiColors.cardBorder),
            ),
            child: Text(
              'LOGO',
              style: small.copyWith(
                fontSize: 9,
                color: template == _Template.boldHeader ? Colors.white70 : BahiColors.muted,
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          name.toUpperCase(),
          style: TextStyle(
            fontSize: 13,
            letterSpacing: 2,
            fontWeight: FontWeight.w600,
            color: template == _Template.boldHeader ? Colors.white : accent,
          ),
        ),
        if (phone != null)
          Text(
            'Phone no.: $phone',
            style: small.copyWith(color: template == _Template.boldHeader ? Colors.white70 : null),
          ),
        if (address.isNotEmpty)
          Text(
            address,
            textAlign: centered ? TextAlign.center : TextAlign.start,
            style: small.copyWith(color: template == _Template.boldHeader ? Colors.white70 : null),
          ),
        if (gstin != null)
          Text(
            'GSTIN: $gstin',
            style: small.copyWith(color: template == _Template.boldHeader ? Colors.white70 : null),
          ),
        if (licence != null)
          Text(
            'License no.: $licence',
            style: small.copyWith(color: template == _Template.boldHeader ? Colors.white70 : null),
          ),
        const SizedBox(height: 10),
        Text(
          'INVOICE',
          style: TextStyle(
            fontSize: template == _Template.editorial ? 34 : 26,
            letterSpacing: template == _Template.editorial ? 8 : 1,
            fontFamily: template == _Template.editorial ? 'serif' : null,
            fontWeight: template == _Template.editorial ? FontWeight.w400 : FontWeight.w800,
            color: template == _Template.boldHeader ? Colors.white : accent,
          ),
        ),
      ],
    );

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 14, offset: Offset(0, 4))],
      ),
      clipBehavior: Clip.antiAlias,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (template == _Template.boldHeader)
            Container(color: accent, padding: const EdgeInsets.all(BahiSpacing.lg), child: header)
          else
            Padding(padding: const EdgeInsets.fromLTRB(28, 24, 28, 0), child: header),
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 20, 28, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('BILL TO', style: small),
                          const SizedBox(height: 4),
                          Text(entry.partyName, style: body.copyWith(fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text('Invoice No. ${entry.invoiceNo ?? '-'}', style: small),
                        const SizedBox(height: 4),
                        Text(_stamp(entry.createdAt), style: small),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                rule(),
                const Row(
                  children: [
                    SizedBox(width: 18, child: Text('#', style: small)),
                    Expanded(flex: 4, child: Text('ITEM NAME', style: small)),
                    Expanded(flex: 2, child: Text('QTY', style: small, textAlign: TextAlign.end)),
                    Expanded(flex: 3, child: Text('PRICE/UNIT', style: small, textAlign: TextAlign.end)),
                    Expanded(flex: 3, child: Text('AMOUNT', style: small, textAlign: TextAlign.end)),
                  ],
                ),
                rule(),
                for (var i = 0; i < lines.length; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Row(
                      children: [
                        SizedBox(width: 18, child: Text('${i + 1}', style: body)),
                        Expanded(flex: 4, child: Text(lines[i].name, style: body)),
                        Expanded(
                          flex: 2,
                          child: Text(lines[i].qtyLabel, style: body, textAlign: TextAlign.end),
                        ),
                        Expanded(
                          flex: 3,
                          child: Text('₹${formatPaiseAsRupees(lines[i].ratePaise)}', style: body, textAlign: TextAlign.end),
                        ),
                        Expanded(
                          flex: 3,
                          child: Text('₹${formatPaiseAsRupees(lines[i].amountPaise)}', style: body, textAlign: TextAlign.end),
                        ),
                      ],
                    ),
                  ),
                rule(),
                Row(
                  children: [
                    const SizedBox(width: 18),
                    Expanded(flex: 4, child: Text('Total (${lines.length} items)', style: body)),
                    Expanded(flex: 2, child: Text(qtyTotal, style: body, textAlign: TextAlign.end)),
                    const Expanded(flex: 3, child: SizedBox()),
                    Expanded(
                      flex: 3,
                      child: Text('₹${formatPaiseAsRupees(subtotal)}', style: body, textAlign: TextAlign.end),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                amountRow('Sub Total', formatPaiseAsRupees(subtotal)),
                if (adjustments != 0)
                  amountRow(
                    adjustments < 0 ? 'Discount' : 'Charges',
                    '${adjustments < 0 ? '− ' : '+ '}${formatPaiseAsRupees(adjustments.abs())}',
                  ),
                Divider(height: 14, color: accent.withValues(alpha: 0.5), indent: 120),
                amountRow('TOTAL', '₹${formatPaiseAsRupees(entry.amountPaise)}', strong: true),
                amountRow('Received', formatPaiseAsRupees(entry.receivedPaise)),
                if (entry.balancePaise > 0) amountRow('Balance', formatPaiseAsRupees(entry.balancePaise)),
                const SizedBox(height: 28),
                const Text('INVOICE AMOUNT IN WORDS', style: small),
                const SizedBox(height: 4),
                Text(paiseInWords(entry.amountPaise), style: body),
                const SizedBox(height: 22),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Demo QR for the prototype -- clearly labelled, not a real UPI code.
                        const SizedBox(width: 72, height: 72, child: CustomPaint(painter: _DemoQrPainter())),
                        const SizedBox(height: 4),
                        const Text('UPI QR (demo)', style: small),
                        const SizedBox(height: 8),
                        _DashedBox(
                          label: '+ Add bank details',
                          size: const Size(110, 26),
                          onTap: () => showComingSoon(context, 'Bank details'),
                        ),
                      ],
                    ),
                    const Spacer(),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        const Text('THANK YOU FOR YOUR BUSINESS', style: small),
                        const SizedBox(height: 22),
                        Container(
                          width: 130,
                          padding: const EdgeInsets.only(bottom: 4),
                          decoration: const BoxDecoration(
                            border: Border(bottom: BorderSide(color: BahiColors.cardBorder)),
                          ),
                          child: Text('For $name', textAlign: TextAlign.center, style: small),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DashedBox extends StatelessWidget {
  const _DashedBox({required this.label, required this.size, required this.onTap});

  final String label;
  final Size size;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: size.width,
        height: size.height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: BahiColors.brandTint.withValues(alpha: 0.6),
          border: Border.all(color: BahiColors.brand.withValues(alpha: 0.5)),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 10, color: BahiColors.ink),
        ),
      ),
    );
  }
}


/// A QR-looking pattern for the prototype's bill -- deliberately labelled "demo" next
/// to it; it encodes nothing and must be replaced by a real UPI QR before use.
class _DemoQrPainter extends CustomPainter {
  const _DemoQrPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const n = 21;
    final cell = size.width / n;
    final ink = Paint()..color = const Color(0xFF111111);
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFFFFFFFF));
    bool finder(int r, int c) {
      for (final (r0, c0) in [(0, 0), (0, n - 7), (n - 7, 0)]) {
        final rr = r - r0, cc = c - c0;
        if (rr >= 0 && rr < 7 && cc >= 0 && cc < 7) {
          final edge = rr == 0 || rr == 6 || cc == 0 || cc == 6;
          final core = rr >= 2 && rr <= 4 && cc >= 2 && cc <= 4;
          return edge || core;
        }
      }
      return false;
    }

    bool inFinderZone(int r, int c) =>
        (r < 8 && c < 8) || (r < 8 && c >= n - 8) || (r >= n - 8 && c < 8);
    for (var r = 0; r < n; r++) {
      for (var c = 0; c < n; c++) {
        final on = inFinderZone(r, c) ? finder(r, c) : ((r * 31 + c * 17 + r * c) % 5 < 2);
        if (on) canvas.drawRect(Rect.fromLTWH(c * cell, r * cell, cell, cell), ink);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
