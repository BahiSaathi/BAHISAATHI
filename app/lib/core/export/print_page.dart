import 'dart:convert';

import 'report.dart';

/// The same report as a page for the browser to print, or "Save as PDF" from its
/// print dialog. Every value is escaped: names are whatever somebody typed.
String printPage(Report report) {
  final e = const HtmlEscape().convert;
  final printable = report.toPrintable();
  final accent = '#${(report.accent & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
  final b = StringBuffer()
    ..write('<!doctype html><html><head><meta charset="utf-8"><title>${e(report.fileName)}</title><style>'
        '@page{size:A4;margin:14mm}body{font:12px system-ui,sans-serif;color:#1e1e1e;margin:0}'
        'header{display:flex;justify-content:space-between;gap:24px;margin-bottom:14px}'
        'h1{font-size:20px;margin:0;color:$accent}h2{font-size:20px;margin:0}'
        'p{margin:2px 0}.muted{color:#666}table{width:100%;border-collapse:collapse}'
        'th{background:$accent;color:#fff;text-align:left;-webkit-print-color-adjust:exact;print-color-adjust:exact}'
        'th,td{padding:5px;border-bottom:1px solid #ddd}tr{break-inside:avoid}.r{text-align:right}'
        '.totals{margin:12px 0 0 auto;width:50%}.totals td{border:0;padding:3px 5px}'
        '.strong{font-weight:700;color:$accent}</style></head><body><header><div>');
  for (final (i, line) in report.shop.indexed) {
    b.write(i == 0 ? '<h1>${e(line)}</h1>' : '<p class="muted">${e(line)}</p>');
  }
  b.write('</div><div class="r"><h2>${e(report.title)}</h2>');
  for (final line in report.info) {
    b.write('<p>${e(line)}</p>');
  }
  b.write('</div></header>');
  void row(String tag, List<String> cells) {
    b.write('<tr>');
    for (final (i, text) in cells.indexed) {
      b.write('<$tag${report.columns[i].right ? ' class="r"' : ''}>${e(text)}</$tag>');
    }
    b.write('</tr>');
  }

  if (report.columns.isNotEmpty) {
    b.write('<table><thead>');
    row('th', [for (final c in report.columns) c.title]);
    b.write('</thead><tbody>');
    for (final cells in printable['rows'] as List<List<String>>) {
      row('td', cells);
    }
    b.write('</tbody></table>');
  }
  b.write('<table class="totals">');
  for (final t in printable['totals'] as List<List<String>>) {
    b.write('<tr${t.length > 2 ? ' class="strong"' : ''}><td>${e(t[0])}</td><td class="r">${e(t[1])}</td></tr>');
  }
  b.write('</table>');
  for (final note in report.notes) {
    b.write('<p class="muted">${e(note)}</p>');
  }
  b.write('</body></html>');
  return b.toString();
}
