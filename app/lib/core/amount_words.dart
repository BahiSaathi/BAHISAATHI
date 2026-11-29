/// Indian-English amount in words for invoices: 76000 paise ->
/// "Seven Hundred Sixty Rupees Only". Crore / Lakh / Thousand grouping, as
/// printed on Indian bills. Integer arithmetic only (CLAUDE.md rule 2).
String paiseInWords(int paise) {
  final negative = paise < 0;
  final abs = paise.abs();
  final rupees = abs ~/ 100;
  final rest = abs % 100;

  final buffer = StringBuffer(negative ? 'Minus ' : '');
  buffer.write(rupees == 0 ? 'Zero' : _number(rupees));
  buffer.write(rupees == 1 ? ' Rupee' : ' Rupees');
  if (rest > 0) buffer.write(' and ${_belowHundred(rest)} Paise');
  buffer.write(' Only');
  return buffer.toString();
}

const _ones = [
  '', 'One', 'Two', 'Three', 'Four', 'Five', 'Six', 'Seven', 'Eight', 'Nine', 'Ten',
  'Eleven', 'Twelve', 'Thirteen', 'Fourteen', 'Fifteen', 'Sixteen', 'Seventeen',
  'Eighteen', 'Nineteen',
];
const _tens = ['', '', 'Twenty', 'Thirty', 'Forty', 'Fifty', 'Sixty', 'Seventy', 'Eighty', 'Ninety'];

String _belowHundred(int n) {
  if (n < 20) return _ones[n];
  final t = _tens[n ~/ 10];
  final o = n % 10;
  return o == 0 ? t : '$t ${_ones[o]}';
}

String _belowThousand(int n) {
  final h = n ~/ 100;
  final r = n % 100;
  final parts = <String>[
    if (h > 0) '${_ones[h]} Hundred',
    if (r > 0) _belowHundred(r),
  ];
  return parts.join(' ');
}

String _number(int n) {
  final parts = <String>[];
  final crore = n ~/ 10000000;
  n %= 10000000;
  final lakh = n ~/ 100000;
  n %= 100000;
  final thousand = n ~/ 1000;
  n %= 1000;
  if (crore > 0) parts.add('${_number(crore)} Crore');
  if (lakh > 0) parts.add('${_belowHundred(lakh)} Lakh');
  if (thousand > 0) parts.add('${_belowHundred(thousand)} Thousand');
  if (n > 0) parts.add(_belowThousand(n));
  return parts.join(' ');
}
