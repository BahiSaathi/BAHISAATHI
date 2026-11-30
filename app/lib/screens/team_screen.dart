import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../theme/app_theme.dart';
import '../widgets/pin_check.dart';

/// "Helpers aur phones" (F7.4, owner only): the shop's people and the phones
/// signed in to it. The owner adds a helper (at most two) and removes a phone;
/// both ask for the PIN when the server wants a fresh check. Everything shown
/// comes from the server; nothing is kept on the phone.
class TeamScreen extends StatefulWidget {
  const TeamScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.thisDeviceId,
    required this.onBack,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// This phone: it cannot be removed from here (that would sign the owner out).
  final String? thisDeviceId;
  final VoidCallback onBack;

  @override
  State<TeamScreen> createState() => _TeamScreenState();
}

class _Team {
  const _Team(this.users, this.devices);
  final List<ShopUser> users;
  final List<ShopDevice> devices;
}

const kMaxHelpers = 2;

class _TeamScreenState extends State<TeamScreen> {
  late Future<_Team> _team = _load();

  Future<_Team> _load() async {
    final results = await Future.wait([
      widget.ledgerRepository.listUsers(widget.accessToken),
      widget.ledgerRepository.listDevices(widget.accessToken),
    ]);
    return _Team(results[0] as List<ShopUser>, results[1] as List<ShopDevice>);
  }

  void _reload() => setState(() => _team = _load());

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _errorText(Object e) {
    if (e is ApiException) {
      return switch (e.details['reason']) {
        'helper_limit_reached' =>
          'Do helper pehle se jude hain. Isse zyada nahi jod sakte.',
        'phone_already_registered' =>
          'Yeh number pehle se kisi dukaan mein juda hai.',
        _ => e.messageHi,
      };
    }
    return 'Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.';
  }

  Future<void> _addHelper() async {
    final added = await showDialog<(String, String)>(
      context: context,
      builder: (_) => const _AddHelperDialog(),
    );
    if (added == null || !mounted) return;
    final (name, email) = added;
    try {
      final done = await runWithPin<bool>(
        context,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        action: () async {
          await widget.ledgerRepository.addHelper(
            accessToken: widget.accessToken,
            email: email,
            displayName: name,
          );
          return true;
        },
      );
      if (done != true) return;
      _say(
        '$name ko Google account invite mil gaya. Woh invited email se sign in karein.',
      );
      _reload();
    } catch (e) {
      _say(_errorText(e));
    }
  }

  Future<void> _revoke(ShopDevice device) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Yeh phone hatayein?'),
        content: Text(
          '${_deviceName(device)} (bill number ${device.seqPrefix}-…) par sign in turant band ho jayega. '
          'Is phone par likha hua hisaab server par surakshit rahega.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Nahi'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Haan, hatayein'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final done = await runWithPin<bool>(
        context,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        action: () async {
          await widget.ledgerRepository.revokeDevice(
            accessToken: widget.accessToken,
            deviceId: device.id,
          );
          return true;
        },
      );
      if (done != true) return;
      _say('Phone hata diya gaya.');
      _reload();
    } catch (e) {
      _say(_errorText(e));
    }
  }

  /// A new recovery code (F7.4): the old one stops working, and this one is
  /// shown here once — the server keeps only its hash.
  Future<void> _newRecoveryCode() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Naya recovery code banayein?'),
        content: const Text(
          'PIN bhool jaane par isi code se naya PIN banta hai. Naya code banate hi purana '
          'code kaam karna band kar dega.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Nahi'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Banayein'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    try {
      final code = await runWithPin<String>(
        context,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        action: () =>
            widget.ledgerRepository.createRecoveryCode(widget.accessToken),
      );
      if (code == null || !mounted) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: const Text('Aapka recovery code'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(
                code,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.5,
                ),
              ),
              const SizedBox(height: BahiSpacing.md),
              const Text(
                'Ise kaagaz par likh kar surakshit rakhein. Yeh dobara nahi dikhega, aur '
                'kisi helper ko na batayein.',
                style: TextStyle(color: BahiColors.muted),
              ),
            ],
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Likh liya'),
            ),
          ],
        ),
      );
    } catch (e) {
      _say(_errorText(e));
    }
  }

  static String _deviceName(ShopDevice d) =>
      (d.model?.isNotEmpty ?? false) ? d.model! : 'Phone';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: widget.onBack,
        ),
        title: const Text('Helpers aur phones'),
      ),
      body: FutureBuilder<_Team>(
        future: _team,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _errorText(snapshot.error!),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: BahiSpacing.md),
                  OutlinedButton(
                    onPressed: _reload,
                    child: const Text('Dobara koshish karein'),
                  ),
                ],
              ),
            );
          }
          final team = snapshot.data!;
          final helpers = team.users.where((u) => !u.isOwner).length;
          return RefreshIndicator(
            onRefresh: () async => _reload(),
            child: ListView(
              padding: const EdgeInsets.all(BahiSpacing.md),
              children: [
                const Text(
                  'Log',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: BahiSpacing.sm),
                for (final u in team.users)
                  Card(
                    child: ListTile(
                      leading: Icon(
                        u.isOwner
                            ? Icons.store_rounded
                            : Icons.person_outline_rounded,
                      ),
                      title: Text(u.displayName),
                      subtitle: Text(
                        '${u.isOwner ? 'Maalik' : 'Helper'} · ${u.hasPin ? 'PIN bana hai' : 'PIN nahi bana'}',
                      ),
                    ),
                  ),
                const SizedBox(height: BahiSpacing.sm),
                if (helpers < kMaxHelpers)
                  OutlinedButton.icon(
                    onPressed: _addHelper,
                    icon: const Icon(Icons.person_add_alt_1_rounded),
                    label: const Text('Helper jodein'),
                  )
                else
                  const Text(
                    'Do helper jude hain — isse zyada nahi jod sakte.',
                    style: TextStyle(color: BahiColors.muted),
                  ),
                const SizedBox(height: BahiSpacing.lg),
                const Text(
                  'Recovery code',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: BahiSpacing.xs),
                const Text(
                  'PIN bhool jaane par isi se naya PIN banta hai.',
                  style: TextStyle(color: BahiColors.muted),
                ),
                const SizedBox(height: BahiSpacing.sm),
                OutlinedButton.icon(
                  onPressed: _newRecoveryCode,
                  icon: const Icon(Icons.key_rounded),
                  label: const Text('Naya recovery code banayein'),
                ),
                const SizedBox(height: BahiSpacing.lg),
                const Text(
                  'Phones',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: BahiSpacing.sm),
                for (final d in team.devices)
                  Card(
                    child: ListTile(
                      leading: Icon(
                        d.revoked
                            ? Icons.phonelink_erase_rounded
                            : Icons.smartphone_rounded,
                      ),
                      title: Text(
                        d.id == widget.thisDeviceId
                            ? '${_deviceName(d)} (yeh phone)'
                            : _deviceName(d),
                      ),
                      subtitle: Text(
                        [
                          d.revoked
                              ? 'Hata diya gaya'
                              : 'Bill number ${d.seqPrefix}-…',
                          // Someone typed wrong PINs to switch to another person here.
                          if (d.switchFailCount > 0)
                            'Galat PIN se profile badalne ki koshish: ${d.switchFailCount}',
                          if (d.switchLockedUntil != null)
                            'Profile badalna abhi band hai',
                        ].join('\n'),
                        style: TextStyle(
                          color: d.revoked || d.switchFailCount > 0
                              ? BahiColors.moneyOut
                              : null,
                        ),
                      ),
                      trailing: d.revoked || d.id == widget.thisDeviceId
                          ? null
                          : TextButton(
                              onPressed: () => _revoke(d),
                              child: const Text('Hatayein'),
                            ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Name and Google email, then a read-back of exactly what will be saved.
class _AddHelperDialog extends StatefulWidget {
  const _AddHelperDialog();

  @override
  State<_AddHelperDialog> createState() => _AddHelperDialogState();
}

class _AddHelperDialogState extends State<_AddHelperDialog> {
  final _name = TextEditingController();
  final _email = TextEditingController();
  bool _review = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _email.dispose();
    super.dispose();
  }

  void _next() {
    final name = _name.text.trim();
    final email = _email.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Naam likhein.');
      return;
    }
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
      setState(() => _error = 'Sahi Google email likhein.');
      return;
    }
    setState(() {
      _error = null;
      _review = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_review) {
      return AlertDialog(
        title: const Text('Yeh helper judega'),
        content: Text(
          '${_name.text.trim()}\n${_email.text.trim()}\n\n'
          'Helper bikri, udhaar, payment aur kharid likh sakenge. Dukaan ka poora hisaab, '
          'kharche aur supplier ko payment sirf aap.',
          style: const TextStyle(fontSize: 16),
        ),
        actions: [
          TextButton(
            onPressed: () => setState(() => _review = false),
            child: const Text('Badlein'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, (_name.text.trim(), _email.text.trim())),
            child: const Text('Jodein'),
          ),
        ],
      );
    }
    return AlertDialog(
      title: const Text('Helper jodein'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(labelText: 'Naam'),
          ),
          TextField(
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            decoration: const InputDecoration(labelText: 'Google email'),
          ),
          if (_error != null) ...[
            const SizedBox(height: BahiSpacing.sm),
            Text(_error!, style: const TextStyle(color: BahiColors.moneyOut)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Rehne dein'),
        ),
        FilledButton(onPressed: _next, child: const Text('Aage')),
      ],
    );
  }
}
