import 'package:material_ui/material_ui.dart';

/// What gets printed at the top of every invoice. The shop name comes from
/// the real `GET /v1/bootstrap`; everything else has no update endpoint yet,
/// so it lives here for the session only and the form says so.
class BusinessProfileStore extends ChangeNotifier {
  String name = '';
  String industry = '';
  String phone1 = '';
  String phone2 = '';
  String email = '';
  String address = '';
  String licenseNo = '';
  String gstin = '';

  /// Sets the server-known shop name, unless the owner already typed one.
  void seedName(String serverName) {
    if (name.isEmpty) {
      name = serverName;
      notifyListeners();
    }
  }

  void save({
    required String name,
    required String industry,
    required String phone1,
    required String phone2,
    required String email,
    required String address,
    required String licenseNo,
    required String gstin,
  }) {
    this.name = name;
    this.industry = industry;
    this.phone1 = phone1;
    this.phone2 = phone2;
    this.email = email;
    this.address = address;
    this.licenseNo = licenseNo;
    this.gstin = gstin;
    notifyListeners();
  }
}
