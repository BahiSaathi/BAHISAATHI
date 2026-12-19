/// One table to take out of the app: a Sale Report, a Daybook, the item list, or
/// a single bill (D-074). The PDF, the Excel file and the print page are all made
/// from this, so they can never disagree.
///
/// Amounts are integer paise and quantities integer milli-units until the moment
/// they become text (CLAUDE.md rule 2); no total is computed by a file writer.
library;

import '../money.dart';
import '../quantity.dart';

enum CellKind {
  /// A [String].
  text,

  /// Integer paise.
  money,

  /// Integer milli-units.
  quantity,
}

class ReportColumn {
  const ReportColumn(this.title, {this.kind = CellKind.text, this.weight = 2});

  final String title;
  final CellKind kind;

  /// Share of the page width.
  final int weight;

  bool get right => kind != CellKind.text;
}

class ReportTotal {
  const ReportTotal(this.label, this.paise, {this.strong = false});

  final String label;
  final int paise;
  final bool strong;
}

class Report {
  const Report({
    required this.title,
    required this.fileName,
    required this.shop,
    this.info = const [],
    this.columns = const [],
    this.rows = const [],
    this.totals = const [],
    this.notes = const [],
    this.accent = 0xFF333333,
  });

  final String title;

  /// Without an extension; made with [safeFileName].
  final String fileName;

  /// The shop's name, then its phone, address, GSTIN.
  final List<String> shop;
  final List<String> info;
  final List<ReportColumn> columns;

  /// One value per column: a String, or an int for money and quantity. Null is
  /// "not known": a dash in print, empty in Excel, never zero.
  final List<List<Object?>> rows;
  final List<ReportTotal> totals;
  final List<String> notes;

  /// ARGB.
  final int accent;

  /// Everything as finished text, for the PDF and the print page.
  Map<String, Object?> toPrintable() => {
        'title': title,
        'accent': accent,
        'shop': shop,
        'info': info,
        'columns': [
          for (final c in columns) {'title': c.title, 'weight': c.weight, 'right': c.right},
        ],
        'rows': [
          for (final row in rows) [for (final (i, c) in columns.indexed) cellText(c.kind, row[i])],
        ],
        'totals': [
          for (final t in totals) [t.label, rupees(t.paise), if (t.strong) 'strong'],
        ],
        'notes': notes,
      };
}

String rupees(int paise) => '₹${formatPaiseAsRupees(paise)}';

String cellText(CellKind kind, Object? value) => value == null
    ? '—'
    : switch (kind) {
        CellKind.text => value as String,
        CellKind.money => rupees(value as int),
        CellKind.quantity => formatQuantity(value as int),
      };

/// Letters of any script and digits; everything else becomes a dash.
String safeFileName(String text) {
  final cleaned = text
      .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final short = String.fromCharCodes(cleaned.runes.take(60));
  return short.isEmpty ? 'BahiSaathi' : short;
}
