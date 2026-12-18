import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/fingerprint.dart';
import '../core/ledger_repository.dart';
import '../theme/app_theme.dart';
import 'pin_check.dart';

/// More → "Fingerprint se PIN" (D-065). Shown only on a phone with a fingerprint
/// enrolled that the server allows (the person's own PERSONAL phone, never a
/// shared counter phone). Turning it on needs the PIN once; the PIN always remains.
class FingerprintSettingTile extends StatefulWidget {
  const FingerprintSettingTile({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;

  @override
  State<FingerprintSettingTile> createState() => _FingerprintSettingTileState();
}

class _FingerprintSettingTileState extends State<FingerprintSettingTile> {
  bool _shown = false;
  bool _on = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final fp = fingerprintPort;
      if (!await fp.available()) return;
      final status = await widget.ledgerRepository.biometricStatus(widget.accessToken);
      final hasKey = await fp.hasKey(kFingerprintAlias);
      if (!mounted) return;
      setState(() {
        _shown = status.allowed;
        _on = status.enabled && hasKey;
      });
    } catch (_) {
      // Offline or an older server: the PIN works as always; nothing to show.
    }
  }

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _turnOn() async {
    final fp = fingerprintPort;
    setState(() => _busy = true);
    try {
      final publicKey = await fp.createKey(kFingerprintAlias);
      if (!mounted) return;
      // The PIN only: the key just made is not on the server yet.
      final done = await runWithPin<bool>(
        context,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        allowFingerprint: false,
        action: () async {
          await widget.ledgerRepository
              .biometricEnroll(accessToken: widget.accessToken, publicKeyB64: publicKey);
          return true;
        },
      );
      if (done != true) {
        await fp.deleteKey(kFingerprintAlias);
        return;
      }
      if (mounted) setState(() => _on = true);
      _say('Fingerprint chalu. Ab PIN ki jagah fingerprint lagega — PIN bhi chalta rahega.');
    } on ApiException catch (e) {
      await fp.deleteKey(kFingerprintAlias);
      _say(e.details['reason'] == 'shared_device'
          ? 'Dukaan ke shared phone par fingerprint nahi chalta — wahan PIN hi lagega.'
          : 'Fingerprint chalu nahi hua: ${e.messageHi}');
    } on FingerprintException {
      await fp.deleteKey(kFingerprintAlias);
      _say('Is phone par fingerprint chalu nahi ho saka. PIN chalta rahega.');
    } catch (_) {
      await fp.deleteKey(kFingerprintAlias);
      _say('Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _turnOff() async {
    setState(() => _busy = true);
    try {
      await widget.ledgerRepository.biometricDisable(widget.accessToken);
      await fingerprintPort.deleteKey(kFingerprintAlias);
      if (mounted) setState(() => _on = false);
      _say('Fingerprint band. Ab PIN lagega.');
    } catch (_) {
      _say('Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_shown) return const SizedBox.shrink();
    return Card(
      child: SwitchListTile(
        secondary: const Icon(Icons.fingerprint, color: BahiColors.brand, size: 32),
        title: const Text('Fingerprint se PIN',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
        subtitle: const Text('Entry hatane jaise kaamon mein PIN ki jagah. Sirf is phone par.'),
        value: _on,
        onChanged: _busy ? null : (v) => v ? _turnOn() : _turnOff(),
      ),
    );
  }
}
