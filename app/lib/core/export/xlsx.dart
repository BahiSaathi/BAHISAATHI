/// A [Report] as an Excel file (D-074), written directly: an .xlsx is a zip of
/// small XML files, and an uncompressed zip needs no package.
///
/// Amounts go in as decimal text made from integer paise ("1234.50"), so Excel
/// gets real numbers to add up and this app never holds one as a double.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../money.dart';
import '../quantity.dart';
import 'report.dart';

const kXlsxMime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

// Cell styles, in the order styles.xml lists them.
const _plain = 0, _bold = 1, _head = 2, _money = 3, _boldMoney = 4, _qty = 5;

Uint8List buildXlsx(Report report) {
  final rows = <String>[];
  void row(List<String> Function(int n) cells) {
    final n = rows.length + 1;
    rows.add('<row r="$n">${cells(n).join()}</row>');
  }

  for (final (i, line) in report.shop.indexed) {
    row((n) => [_text(0, n, line, i == 0 ? _bold : _plain)]);
  }
  row((n) => [_text(0, n, report.title, _bold)]);
  for (final line in report.info) {
    row((n) => [_text(0, n, line)]);
  }
  row((_) => const []);
  if (report.columns.isNotEmpty) {
    row((n) => [for (final (i, c) in report.columns.indexed) _text(i, n, c.title, _head)]);
    for (final values in report.rows) {
      row((n) => [for (final (i, c) in report.columns.indexed) _cell(i, n, c.kind, values[i])]);
    }
    row((_) => const []);
  }
  for (final t in report.totals) {
    row((n) => [
          _text(0, n, t.label, t.strong ? _bold : _plain),
          _number(1, n, formatPaiseAsRupees(t.paise), t.strong ? _boldMoney : _money),
        ]);
  }
  for (final note in report.notes) {
    row((n) => [_text(0, n, note)]);
  }

  final widths = [
    for (final (i, c) in report.columns.indexed)
      '<col min="${i + 1}" max="${i + 1}" width="${8 + c.weight * 4}" customWidth="1"/>',
  ].join();
  const ns = 'http://schemas.openxmlformats.org';
  const office = 'application/vnd.openxmlformats-officedocument.spreadsheetml';
  const head = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
  return _zip({
    '[Content_Types].xml': '$head<Types xmlns="$ns/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="$office.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="$office.worksheet+xml"/>'
        '<Override PartName="/xl/styles.xml" ContentType="$office.styles+xml"/>'
        '</Types>',
    '_rels/.rels': '$head<Relationships xmlns="$ns/package/2006/relationships">'
        '<Relationship Id="rId1" Type="$ns/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>',
    'xl/workbook.xml': '$head<workbook xmlns="$ns/spreadsheetml/2006/main" '
        'xmlns:r="$ns/officeDocument/2006/relationships">'
        '<sheets><sheet name="${_xml(_sheetName(report.title))}" sheetId="1" r:id="rId1"/></sheets></workbook>',
    'xl/_rels/workbook.xml.rels': '$head<Relationships xmlns="$ns/package/2006/relationships">'
        '<Relationship Id="rId1" Type="$ns/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="$ns/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        '</Relationships>',
    'xl/styles.xml': '$head<styleSheet xmlns="$ns/spreadsheetml/2006/main">'
        '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>'
        '<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
        '<fills count="3"><fill><patternFill patternType="none"/></fill>'
        '<fill><patternFill patternType="gray125"/></fill>'
        '<fill><patternFill patternType="solid"><fgColor rgb="FFE8E8E8"/></patternFill></fill></fills>'
        '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
        '<cellXfs count="6">'
        '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
        '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
        '<xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/>'
        '<xf numFmtId="4" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
        '<xf numFmtId="4" fontId="1" fillId="0" borderId="0" xfId="0" applyNumberFormat="1" applyFont="1"/>'
        '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
        '</cellXfs></styleSheet>',
    'xl/worksheets/sheet1.xml': '$head<worksheet xmlns="$ns/spreadsheetml/2006/main">'
        '${widths.isEmpty ? '' : '<cols>$widths</cols>'}'
        '<sheetData>${rows.join()}</sheetData></worksheet>',
  });
}

/// Excel: at most 31 characters, none of []:*?/\'.
String _sheetName(String title) {
  final clean = title.replaceAll(RegExp(r"[\[\]:*?/\\']"), ' ').trim();
  return clean.isEmpty ? 'Report' : String.fromCharCodes(clean.runes.take(31));
}

String _ref(int column, int row) => '${String.fromCharCode(65 + column)}$row'; // no report is wider than Z

String _cell(int column, int row, CellKind kind, Object? value) => value == null
    ? ''
    : switch (kind) {
        CellKind.text => _text(column, row, value as String),
        CellKind.money => _number(column, row, formatPaiseAsRupees(value as int), _money),
        CellKind.quantity => _number(column, row, milliToDecimalString(value as int), _qty),
      };

/// An inline string: whatever was typed stays text, so a name starting with "="
/// can never run as a formula.
String _text(int column, int row, String value, [int style = _plain]) =>
    '<c r="${_ref(column, row)}" s="$style" t="inlineStr"><is><t xml:space="preserve">${_xml(value)}</t></is></c>';

String _number(int column, int row, String decimal, int style) =>
    '<c r="${_ref(column, row)}" s="$style"><v>$decimal</v></c>';

String _xml(String s) => s
    // Characters XML 1.0 does not allow at all would make Excel refuse the file.
    .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]'), '')
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

// ------------------------------------------------------------------- zip

final List<int> _crcTable = List.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) == 1 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
  }
  return c;
});

int _crc32(List<int> bytes) {
  var c = 0xFFFFFFFF;
  for (final b in bytes) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >>> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

Uint8List _zip(Map<String, String> files) {
  final out = BytesBuilder();
  final directory = BytesBuilder();
  for (final MapEntry(:key, :value) in files.entries) {
    final name = ascii.encode(key);
    final data = utf8.encode(value);
    final offset = out.length;
    // Shared by the local and central headers: version 2.0, no flags, stored, 1 Jan 1980.
    final common = [
      ..._le(20, 2),
      ..._le(0, 2),
      ..._le(0, 2),
      ..._le(0, 2),
      ..._le(0x21, 2),
      ..._le(_crc32(data), 4),
      ..._le(data.length, 4),
      ..._le(data.length, 4),
      ..._le(name.length, 2),
      ..._le(0, 2),
    ];
    out
      ..add([0x50, 0x4B, 3, 4, ...common])
      ..add(name)
      ..add(data);
    directory
      ..add([0x50, 0x4B, 1, 2, ..._le(20, 2), ...common])
      ..add([..._le(0, 2), ..._le(0, 2), ..._le(0, 2), ..._le(0, 4), ..._le(offset, 4)])
      ..add(name);
  }
  final start = out.length;
  final size = directory.length;
  out
    ..add(directory.takeBytes())
    ..add([0x50, 0x4B, 5, 6, ..._le(0, 2), ..._le(0, 2)])
    ..add([..._le(files.length, 2), ..._le(files.length, 2), ..._le(size, 4), ..._le(start, 4), ..._le(0, 2)]);
  return out.takeBytes();
}

List<int> _le(int value, int bytes) => [for (var i = 0; i < bytes; i++) (value >>> (8 * i)) & 0xFF];
