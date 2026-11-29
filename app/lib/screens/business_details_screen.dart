import 'package:material_ui/material_ui.dart';

import '../core/business_profile_store.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

const _industries = [
  'Kirana / General store',
  'Medical / Pharmacy',
  'Hardware',
  'Kapde / Garments',
  'Electronics & Mobile',
  'Restaurant / Dhaba',
  'Dairy',
  'Stationery',
  'Other',
];

/// "Business details — Printed at the top of every invoice you send", as a
/// tall bottom sheet over the invoice, laid out as the reference.
///
/// The shop name comes from the real `GET /v1/bootstrap`. Nothing here can
/// be written back to the server yet (no update-shop endpoint exists), so
/// Save keeps the details on this device for the session and says exactly
/// that — CLAUDE.md rule 10, no pretend sync.
Future<void> showBusinessDetailsSheet(BuildContext context, BusinessProfileStore profile) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.9,
      maxChildSize: 0.95,
      minChildSize: 0.5,
      builder: (context, scroll) => _BusinessDetailsForm(profile: profile, scrollController: scroll),
    ),
  );
}

class _BusinessDetailsForm extends StatefulWidget {
  const _BusinessDetailsForm({required this.profile, required this.scrollController});

  final BusinessProfileStore profile;
  final ScrollController scrollController;

  @override
  State<_BusinessDetailsForm> createState() => _BusinessDetailsFormState();
}

class _BusinessDetailsFormState extends State<_BusinessDetailsForm> {
  late final _name = TextEditingController(text: widget.profile.name);
  late final _phone1 = TextEditingController(text: widget.profile.phone1);
  late final _phone2 = TextEditingController(text: widget.profile.phone2);
  late final _email = TextEditingController(text: widget.profile.email);
  late final _address = TextEditingController(text: widget.profile.address);
  late final _license = TextEditingController(text: widget.profile.licenseNo);
  late final _gstin = TextEditingController(text: widget.profile.gstin);
  late String _industry = widget.profile.industry;
  String? _error;

  @override
  void dispose() {
    for (final c in [_name, _phone1, _phone2, _email, _address, _license, _gstin]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _chooseIndustry() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(BahiSpacing.lg, 0, BahiSpacing.lg, BahiSpacing.sm),
              child: Text('Industry chunein', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            ),
            for (final industry in _industries)
              ListTile(
                title: Text(industry),
                trailing: industry == _industry ? const Icon(Icons.check, color: BahiColors.brand) : null,
                onTap: () => Navigator.pop(sheet, industry),
              ),
          ],
        ),
      ),
    );
    if (picked != null) setState(() => _industry = picked);
  }

  void _save() {
    final phone1 = _phone1.text.trim();
    final phone2 = _phone2.text.trim();
    final gstin = _gstin.text.trim().toUpperCase();
    final email = _email.text.trim();
    String? error;
    if (_name.text.trim().isEmpty) {
      error = 'Business name likhein';
    } else if (phone1.isNotEmpty && !RegExp(r'^\d{10}$').hasMatch(phone1)) {
      error = 'Phone number 1 — 10 digit ka hona chahiye';
    } else if (phone2.isNotEmpty && !RegExp(r'^\d{10}$').hasMatch(phone2)) {
      error = 'Phone number 2 — 10 digit ka hona chahiye';
    } else if (email.isNotEmpty && !RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email)) {
      error = 'Sahi email likhein';
    } else if (gstin.isNotEmpty && gstin.length != 15) {
      error = 'GSTIN 15 akshar ka hota hai';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    widget.profile.save(
      name: _name.text.trim(),
      industry: _industry,
      phone1: phone1,
      phone2: phone2,
      email: email,
      address: _address.text.trim(),
      licenseNo: _license.text.trim(),
      gstin: gstin,
    );
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    messenger.showSnackBar(
      const SnackBar(content: Text('Is device par save hua — server par sync abhi available nahi hai.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    const gap = SizedBox(height: BahiSpacing.sm + 4);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: Column(
        children: [
          Expanded(
            child: ListView(
              controller: widget.scrollController,
              padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, 0, BahiSpacing.lg, BahiSpacing.md),
              children: [
                const Text('Business details', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                const Text(
                  'Printed at the top of every invoice you send.',
                  style: TextStyle(fontSize: 16, color: BahiColors.muted),
                ),
                const SizedBox(height: BahiSpacing.lg),
                BahiLabeledField(label: 'Business name', controller: _name),
                gap,
                Card(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(BahiSpacing.md + 4, 14, BahiSpacing.md, 14),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'INDUSTRY',
                                style: TextStyle(
                                  fontSize: 13,
                                  letterSpacing: 1.1,
                                  fontWeight: FontWeight.w600,
                                  color: BahiColors.muted,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                _industry.isEmpty ? 'Not chosen yet' : _industry,
                                style: TextStyle(
                                  fontSize: 18,
                                  color: _industry.isEmpty ? BahiColors.muted : BahiColors.ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                        BahiPill(label: 'Choose', dense: true, onPressed: _chooseIndustry),
                      ],
                    ),
                  ),
                ),
                gap,
                BahiLabeledField(
                  label: 'Phone number 1',
                  controller: _phone1,
                  hint: '10-digit number',
                  keyboardType: TextInputType.phone,
                  maxLength: 10,
                ),
                gap,
                BahiLabeledField(
                  label: 'Phone number 2',
                  controller: _phone2,
                  hint: '10-digit number',
                  keyboardType: TextInputType.phone,
                  maxLength: 10,
                ),
                gap,
                BahiLabeledField(
                  label: 'Email ID',
                  controller: _email,
                  hint: 'name@example.com',
                  keyboardType: TextInputType.emailAddress,
                ),
                gap,
                BahiLabeledField(
                  label: 'Business address',
                  controller: _address,
                  hint: 'Shop number, street, area',
                  maxLines: 3,
                ),
                gap,
                BahiLabeledField(
                  label: 'Shop license number',
                  controller: _license,
                  hint: 'Drug, FSSAI or trade license — printed on invoices',
                ),
                gap,
                BahiLabeledField(label: 'GSTIN', controller: _gstin, hint: '15-character GST number', maxLength: 15),
                const SizedBox(height: BahiSpacing.md),
                const Text(
                  'Shop ka naam server se aata hai. Baaki details abhi sirf is device par '
                  'rehti hain — app band karne par dobara bharni hongi.',
                  style: TextStyle(fontSize: 13, color: BahiColors.muted),
                ),
                if (_error != null) ...[
                  const SizedBox(height: BahiSpacing.sm),
                  Text(_error!, style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16)),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(BahiSpacing.lg, 0, BahiSpacing.lg, BahiSpacing.md),
            child: SafeArea(
              top: false,
              child: BahiPill(label: 'Save', style: BahiPillStyle.filled, expand: true, onPressed: _save),
            ),
          ),
        ],
      ),
    );
  }
}
