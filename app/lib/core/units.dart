/// The units an item can be counted in, exactly as the shop says them —
/// the same list the server enforces (`product.unit`, decision D-049).
/// '' means "no unit". Each item keeps its own unit; quantities and prices
/// are in that unit (₹45.50 per kg is 4550 paise per kg, exact).
const List<String> kUnitOptions = ['', 'pcs', 'kg', 'g', 'l', 'ml', 'dozen', 'packet', 'box'];

String unitDisplayName(String unit) => unit.isEmpty ? 'No unit' : unit;
