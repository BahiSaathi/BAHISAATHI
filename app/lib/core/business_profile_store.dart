import 'package:material_ui/material_ui.dart';

import 'api_client.dart';
import 'ledger_repository.dart';

/// The shop's CURRENT business details, from the server (F6, D-052).
///
/// A view of `GET /v1/shop/profile`, shared by the More tab, the Business
/// Details form and invoices of entries that carry no details of their own.
/// A server sale's invoice never reads this: it prints the version the bill
/// was issued under ([ActivityEntry.business]).
class BusinessProfileStore extends ChangeNotifier {
  BusinessProfileRecord? record;

  /// Set when the last load failed; the UI says so rather than showing blanks
  /// as if they were the shop's details.
  Object? loadError;

  /// Until the profile loads: the shop name the bootstrap already returned.
  String _seededName = '';

  String get name => record?.businessName ?? _seededName;
  String get businessType => record?.businessType ?? '';

  /// Kept for callers that only have the bootstrap name before the profile
  /// has loaded; never overrides a loaded profile.
  void seedName(String serverName) {
    if (record == null && _seededName.isEmpty) {
      _seededName = serverName;
      notifyListeners();
    }
  }

  void apply(BusinessProfileRecord profile) {
    record = profile;
    loadError = null;
    notifyListeners();
  }

  Future<void> load(LedgerRepository repository, String accessToken) async {
    try {
      apply(await repository.getBusinessProfile(accessToken));
    } catch (e) {
      loadError = e;
      notifyListeners();
    }
  }
}
