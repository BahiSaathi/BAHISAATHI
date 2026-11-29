import 'package:bahisaathi/core/amount_words.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the reference invoice amount', () {
    expect(paiseInWords(76000), 'Seven Hundred Sixty Rupees Only');
  });

  test('singular rupee and zero', () {
    expect(paiseInWords(100), 'One Rupee Only');
    expect(paiseInWords(0), 'Zero Rupees Only');
  });

  test('paise are spelled out, never rounded away', () {
    expect(paiseInWords(50050), 'Five Hundred Rupees and Fifty Paise Only');
    expect(paiseInWords(1), 'Zero Rupees and One Paise Only');
  });

  test('Indian grouping: thousand, lakh, crore', () {
    expect(paiseInWords(1250000), 'Twelve Thousand Five Hundred Rupees Only');
    expect(paiseInWords(345678900), 'Thirty Four Lakh Fifty Six Thousand Seven Hundred Eighty Nine Rupees Only');
    expect(paiseInWords(1000000000), 'One Crore Rupees Only');
    expect(paiseInWords(1234567800), 'One Crore Twenty Three Lakh Forty Five Thousand Six Hundred Seventy Eight Rupees Only');
  });

  test('teens and exact tens', () {
    expect(paiseInWords(1900), 'Nineteen Rupees Only');
    expect(paiseInWords(9000), 'Ninety Rupees Only');
    expect(paiseInWords(11100), 'One Hundred Eleven Rupees Only');
  });
}
