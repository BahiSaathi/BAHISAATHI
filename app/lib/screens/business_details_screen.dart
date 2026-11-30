import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_profile_store.dart';
import '../core/ledger_repository.dart';
import '../theme/app_theme.dart';
import '../widgets/ui_kit.dart';

const kBusinessTypes = [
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

/// India's 28 states and 8 union territories — the same list the server
/// accepts (`tenancy/profile.py INDIAN_STATES`).
const kIndianStates = [
  'Andhra Pradesh',
  'Arunachal Pradesh',
  'Assam',
  'Bihar',
  'Chhattisgarh',
  'Goa',
  'Gujarat',
  'Haryana',
  'Himachal Pradesh',
  'Jharkhand',
  'Karnataka',
  'Kerala',
  'Madhya Pradesh',
  'Maharashtra',
  'Manipur',
  'Meghalaya',
  'Mizoram',
  'Nagaland',
  'Odisha',
  'Punjab',
  'Rajasthan',
  'Sikkim',
  'Tamil Nadu',
  'Telangana',
  'Tripura',
  'Uttar Pradesh',
  'Uttarakhand',
  'West Bengal',
  'Andaman and Nicobar Islands',
  'Chandigarh',
  'Dadra and Nagar Haveli and Daman and Diu',
  'Delhi',
  'Jammu and Kashmir',
  'Ladakh',
  'Lakshadweep',
  'Puducherry',
];

/// What the server's `details.field` means, said plainly.
const _fieldErrors = {
  'business_name': 'Business name likhein (120 akshar tak)',
  'owner_name': 'Owner ka naam bahut lamba hai',
  'phone1': 'Phone number 1 — 10 digit ka mobile number likhein',
  'phone2': 'Phone number 2 — 10 digit ka mobile number likhein',
  'email': 'Sahi email likhein',
  'address_line': 'Address bahut lamba hai',
  'city': 'Shahar ka naam bahut lamba hai',
  'state': 'List mein se rajya chunein',
  'pin_code': 'PIN code 6 digit ka hota hai, 0 se shuru nahi',
  'licence_no': 'License number bahut lamba hai',
  'gstin': 'GSTIN sahi nahi hai — 15 akshar, aakhri akshar check hota hai',
};

/// "Business details — printed at the top of every invoice you send" (F6).
///
/// Saved on the server (D-052): the owner edits, a helper sees them read-only.
/// Each save is a new version, so bills already issued keep their details.
Future<void> showBusinessDetailsSheet(
  BuildContext context,
  BusinessProfileStore profile, {
  required LedgerRepository ledgerRepository,
  required String accessToken,
  required bool isOwner,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.9,
      maxChildSize: 0.95,
      minChildSize: 0.5,
      builder: (context, scroll) => BusinessDetailsForm(
        profile: profile,
        ledgerRepository: ledgerRepository,
        accessToken: accessToken,
        isOwner: isOwner,
        scrollController: scroll,
      ),
    ),
  );
}

class BusinessDetailsForm extends StatefulWidget {
  const BusinessDetailsForm({
    super.key,
    required this.profile,
    required this.ledgerRepository,
    required this.accessToken,
    required this.isOwner,
    this.scrollController,
  });

  final BusinessProfileStore profile;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final bool isOwner;
  final ScrollController? scrollController;

  @override
  State<BusinessDetailsForm> createState() => _BusinessDetailsFormState();
}

class _BusinessDetailsFormState extends State<BusinessDetailsForm> {
  final _name = TextEditingController();
  final _owner = TextEditingController();
  final _phone1 = TextEditingController();
  final _phone2 = TextEditingController();
  final _email = TextEditingController();
  final _address = TextEditingController();
  final _city = TextEditingController();
  final _pin = TextEditingController();
  final _licence = TextEditingController();
  final _gstin = TextEditingController();
  String? _type;
  String? _state;
  String? _error;
  bool _saving = false;
  int? _filledFromVersion;

  List<TextEditingController> get _controllers => [
    _name,
    _owner,
    _phone1,
    _phone2,
    _email,
    _address,
    _city,
    _pin,
    _licence,
    _gstin,
  ];

  @override
  void initState() {
    super.initState();
    widget.profile.addListener(_fill);
    _fill();
    // Always re-read on open: another of the owner's phones may have saved since
    // this one loaded, and a form filled from old details would save them back.
    widget.profile.load(widget.ledgerRepository, widget.accessToken);
  }

  @override
  void dispose() {
    widget.profile.removeListener(_fill);
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  /// Fills the form from the server's current version, once per version, so
  /// a reload never wipes what the owner is typing.
  void _fill() {
    final p = widget.profile.record;
    if (p == null || p.version == _filledFromVersion) {
      if (mounted) setState(() {});
      return;
    }
    _filledFromVersion = p.version;
    _name.text = p.businessName;
    _owner.text = p.ownerName ?? '';
    _phone1.text = BusinessProfileRecord.localPhone(p.phone1) ?? '';
    _phone2.text = BusinessProfileRecord.localPhone(p.phone2) ?? '';
    _email.text = p.email ?? '';
    _address.text = p.addressLine ?? '';
    _city.text = p.city ?? '';
    _pin.text = p.pinCode ?? '';
    _licence.text = p.licenceNo ?? '';
    _gstin.text = p.gstin ?? '';
    _type = p.businessType;
    _state = p.state;
    if (mounted) setState(() {});
  }

  Future<String?> _choose(String title, List<String> options, String? current) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(sheet).size.height * 0.7,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  BahiSpacing.lg,
                  0,
                  BahiSpacing.lg,
                  BahiSpacing.sm,
                ),
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              for (final option in options)
                ListTile(
                  title: Text(option),
                  trailing: option == current
                      ? const Icon(Icons.check, color: BahiColors.brand)
                      : null,
                  onTap: () => Navigator.pop(sheet, option),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String? _opt(TextEditingController c) {
    final v = c.text.trim();
    return v.isEmpty ? null : v;
  }

  Future<void> _save() async {
    String? error;
    final phone1 = _phone1.text.trim();
    final phone2 = _phone2.text.trim();
    final pin = _pin.text.trim();
    final gstin = _gstin.text.trim().toUpperCase();
    if (_name.text.trim().isEmpty) {
      error = _fieldErrors['business_name'];
    } else if (phone1.isNotEmpty && !RegExp(r'^\d{10}$').hasMatch(phone1)) {
      error = _fieldErrors['phone1'];
    } else if (phone2.isNotEmpty && !RegExp(r'^\d{10}$').hasMatch(phone2)) {
      error = _fieldErrors['phone2'];
    } else if (pin.isNotEmpty && !RegExp(r'^[1-9]\d{5}$').hasMatch(pin)) {
      error = _fieldErrors['pin_code'];
    } else if (gstin.isNotEmpty && gstin.length != 15) {
      error = _fieldErrors['gstin'];
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final before = widget.profile.record?.version;
    try {
      final saved = await widget.ledgerRepository.saveBusinessProfile(
        accessToken: widget.accessToken,
        details: BusinessProfileRecord(
          version: before!,
          businessName: _name.text.trim(),
          ownerName: _opt(_owner),
          businessType: _type,
          phone1: phone1.isEmpty ? null : phone1,
          phone2: phone2.isEmpty ? null : phone2,
          email: _opt(_email),
          addressLine: _opt(_address),
          city: _opt(_city),
          state: _state,
          pinCode: pin.isEmpty ? null : pin,
          licenceNo: _opt(_licence),
          gstin: gstin.isEmpty ? null : gstin,
        ),
      );
      if (!mounted) return;
      _filledFromVersion = null;
      widget.profile.apply(saved);
      final messenger = ScaffoldMessenger.of(context);
      Navigator.maybePop(context);
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            saved.version == before
                ? 'Koi badlav nahi tha — details pehle jaise hain.'
                : 'Business details save hue. Pichhle bill apni purani details hi dikhayenge.',
          ),
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.code == 'STALE_VERSION') {
        // Someone saved from another phone since this form was filled. Load
        // theirs (the form refills from it) rather than overwrite it.
        await widget.profile.load(widget.ledgerRepository, widget.accessToken);
        if (mounted) {
          setState(
            () => _error =
                'Yeh details doosre phone se badli gayi thi — nayi details bhar di '
                'gayi hain. Apna badlav dobara karke Save karein.',
          );
        }
        return;
      }
      // A service error names one `field`; a schema error lists `fields`.
      final fields = e.details['fields'];
      final field =
          e.details['field'] ??
          (fields is List && fields.isNotEmpty && fields.first is Map
              ? (fields.first as Map)['field']
              : null);
      setState(() => _error = _fieldErrors[field] ?? e.messageHi);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Network se baat nahi ho payi. Dobara Save dabayein.',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _chooser(String label, String? value, VoidCallback? onTap) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          BahiSpacing.md + 4,
          14,
          BahiSpacing.md,
          14,
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label.toUpperCase(),
                    style: const TextStyle(
                      fontSize: 13,
                      letterSpacing: 1.1,
                      fontWeight: FontWeight.w600,
                      color: BahiColors.muted,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    value ?? 'Not chosen yet',
                    style: TextStyle(
                      fontSize: 18,
                      color: value == null ? BahiColors.muted : BahiColors.ink,
                    ),
                  ),
                ],
              ),
            ),
            if (onTap != null)
              BahiPill(label: 'Choose', dense: true, onPressed: onTap),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const gap = SizedBox(height: BahiSpacing.sm + 4);
    final record = widget.profile.record;
    final editable = widget.isOwner && !_saving;
    Widget field(
      String label,
      TextEditingController c, {
      String? hint,
      TextInputType? keyboard,
      int? maxLength,
      int maxLines = 1,
    }) => AbsorbPointer(
      absorbing: !editable,
      child: BahiLabeledField(
        label: label,
        controller: c,
        hint: hint,
        keyboardType: keyboard,
        maxLength: maxLength,
        maxLines: maxLines,
      ),
    );

    final Widget body;
    if (record == null) {
      body = widget.profile.loadError == null
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Business details load nahi hui.',
                    style: TextStyle(fontSize: 17),
                  ),
                  TextButton(
                    onPressed: () => widget.profile.load(
                      widget.ledgerRepository,
                      widget.accessToken,
                    ),
                    child: const Text('Dobara koshish karein'),
                  ),
                ],
              ),
            );
    } else {
      body = ListView(
        controller: widget.scrollController,
        padding: const EdgeInsets.fromLTRB(
          BahiSpacing.lg,
          0,
          BahiSpacing.lg,
          BahiSpacing.md,
        ),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(BahiSpacing.md),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: const BoxDecoration(
                      color: BahiColors.brandTint,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.storefront_rounded,
                      color: BahiColors.brand,
                    ),
                  ),
                  const SizedBox(width: BahiSpacing.md),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Business details',
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        SizedBox(height: 4),
                        Text(
                          'Printed at the top of every invoice you send.',
                          style: TextStyle(
                            fontSize: 15,
                            color: BahiColors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (!widget.isOwner) ...[
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Sirf owner yeh details badal sakte hain.',
              style: TextStyle(fontSize: 15, color: BahiColors.attention),
            ),
          ],
          const SizedBox(height: BahiSpacing.md),
          field('Business name', _name, maxLength: 120),
          gap,
          field('Owner name', _owner, hint: 'Optional', maxLength: 80),
          gap,
          _chooser(
            'Business type',
            _type,
            editable
                ? () async {
                    final picked = await _choose(
                      'Business type chunein',
                      kBusinessTypes,
                      _type,
                    );
                    if (picked != null) setState(() => _type = picked);
                  }
                : null,
          ),
          gap,
          field(
            'Phone number 1',
            _phone1,
            hint: '10-digit mobile',
            keyboard: TextInputType.phone,
            maxLength: 10,
          ),
          gap,
          field(
            'Phone number 2',
            _phone2,
            hint: '10-digit mobile',
            keyboard: TextInputType.phone,
            maxLength: 10,
          ),
          gap,
          field(
            'Email ID',
            _email,
            hint: 'name@example.com',
            keyboard: TextInputType.emailAddress,
            maxLength: 120,
          ),
          gap,
          field(
            'Address',
            _address,
            hint: 'Shop number, street, area',
            maxLines: 2,
            maxLength: 200,
          ),
          gap,
          field('City', _city, maxLength: 60),
          gap,
          _chooser(
            'State',
            _state,
            editable
                ? () async {
                    final picked = await _choose(
                      'Rajya chunein',
                      kIndianStates,
                      _state,
                    );
                    if (picked != null) setState(() => _state = picked);
                  }
                : null,
          ),
          gap,
          field(
            'PIN code',
            _pin,
            hint: '6 digits',
            keyboard: TextInputType.number,
            maxLength: 6,
          ),
          gap,
          field(
            'Shop license number',
            _licence,
            hint: 'Drug, FSSAI or trade license — printed on invoices',
            maxLength: 60,
          ),
          gap,
          field(
            'GSTIN',
            _gstin,
            hint: 'Optional — 15-character GST number',
            maxLength: 15,
          ),
          const SizedBox(height: BahiSpacing.sm),
          const Text(
            'Server par save hota hai. Badalne par naye bills nayi details dikhayenge — '
            'pichhle bills wahi details dikhate rahenge jo bill bante waqt thi.',
            style: TextStyle(fontSize: 13, color: BahiColors.muted),
          ),
        ],
      );
    }

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        children: [
          Expanded(child: body),
          if (widget.isOwner && record != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                BahiSpacing.lg,
                0,
                BahiSpacing.lg,
                BahiSpacing.md,
              ),
              child: SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Next to Save, not at the end of a long form where it
                    // would go unseen (found on the emulator).
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: BahiSpacing.sm),
                        child: Text(
                          _error!,
                          style: const TextStyle(
                            color: BahiColors.moneyOut,
                            fontSize: 16,
                          ),
                        ),
                      ),
                    _saving
                        ? const Center(
                            heightFactor: 1.5,
                            child: CircularProgressIndicator(),
                          )
                        : BahiPill(
                            label: 'Save',
                            style: BahiPillStyle.filled,
                            expand: true,
                            onPressed: _save,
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
