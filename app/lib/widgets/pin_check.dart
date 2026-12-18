import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/fingerprint.dart';
import '../core/ledger_repository.dart';
import '../theme/app_theme.dart';

/// Runs [action]. If the server answers that it needs a fresh PIN
/// (`REAUTH_REQUIRED`, F7.4: adding a helper, removing a phone), asks for the
/// fingerprint when it is on for this phone (D-065), else — or if that does
/// not work out — the PIN; then runs [action] exactly once more.
/// Returns null when the person cancels. Every other error is rethrown.
///
/// [allowFingerprint] false: the PIN only (turning fingerprint on).
Future<T?> runWithPin<T>(
  BuildContext context, {
  required LedgerRepository ledgerRepository,
  required String accessToken,
  required Future<T> Function() action,
  bool allowFingerprint = true,
}) async {
  try {
    return await action();
  } on ApiException catch (e) {
    if (e.code != 'REAUTH_REQUIRED') rethrow;
  }
  if (!context.mounted) return null;
  if (allowFingerprint && await checkWithFingerprint(ledgerRepository, accessToken)) {
    return action();
  }
  if (!context.mounted) return null;
  final ok = await showPinCheck(context, ledgerRepository: ledgerRepository, accessToken: accessToken);
  if (ok != true) return null;
  return action();
}

/// The fingerprint in place of the PIN (D-065): the server's challenge, signed
/// by the phone's fingerprint-bound key, checked by the server — which then
/// opens the same window a PIN opens. False whenever it does not work out
/// (off, cancelled, fingers changed, refused, offline): the caller asks for the
/// PIN instead. Never throws.
Future<bool> checkWithFingerprint(LedgerRepository repo, String accessToken) async {
  final fp = fingerprintPort;
  try {
    if (!await fp.available() || !await fp.hasKey(kFingerprintAlias)) return false;
    final challenge = await repo.biometricChallenge(accessToken);
    final signature = await fp.sign(kFingerprintAlias, challenge,
        title: 'Fingerprint lagaiye', subtitle: 'PIN ki jagah', cancel: 'PIN daalein');
    await repo.biometricVerify(
        accessToken: accessToken, challenge: challenge, signatureB64: signature);
    return true;
  } on FingerprintException {
    // KEY_INVALIDATED: the phone already threw the key away; the server's copy
    // can never verify again. Either way: the PIN.
    return false;
  } on ApiException catch (e) {
    if (e.code == 'BIOMETRIC_INVALID' && e.details['reason'] == 'not_enabled') {
      await fp.deleteKey(kFingerprintAlias); // turned off elsewhere: tidy this phone
    }
    return false;
  } catch (_) {
    return false;
  }
}

/// The PIN dialog. Verifies with the server; if this person has no PIN yet,
/// it lets them create one first (entered twice), then verifies it. True when
/// the session now carries a fresh PIN check.
Future<bool?> showPinCheck(
  BuildContext context, {
  required LedgerRepository ledgerRepository,
  required String accessToken,
  bool startWithSetup = false,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PinDialog(
      ledgerRepository: ledgerRepository,
      accessToken: accessToken,
      startWithSetup: startWithSetup,
    ),
  );
}

class PinDialog extends StatefulWidget {
  const PinDialog({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    this.startWithSetup = false,
  });

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final bool startWithSetup;

  @override
  State<PinDialog> createState() => _PinDialogState();
}

enum _Mode { check, create, recover }

class _PinDialogState extends State<PinDialog> {
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _again = TextEditingController();
  late _Mode _mode = widget.startWithSetup ? _Mode.create : _Mode.check;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _code.dispose();
    _pin.dispose();
    _again.dispose();
    super.dispose();
  }

  /// A new PIN is exactly 4 digits (D-064); checking accepts the 4-8 digits a
  /// PIN chosen before that rule may have.
  bool _valid(String pin) =>
      RegExp(_mode == _Mode.check ? r'^\d{4,8}$' : r'^\d{4}$').hasMatch(pin);

  void _switchTo(_Mode mode, {String? error}) => setState(() {
        _mode = mode;
        _pin.clear();
        _again.clear();
        _code.clear();
        _error = error;
      });

  Future<void> _submit() async {
    final pin = _pin.text;
    if (!_valid(pin)) {
      setState(() => _error = _mode == _Mode.check
          ? 'PIN 4 se 8 ankon ka hota hai.'
          : 'Naya PIN 4 ankon ka hona chahiye.');
      return;
    }
    if (_mode != _Mode.check && pin != _again.text) {
      setState(() => _error = 'Dono PIN ek jaise nahi hain.');
      return;
    }
    if (_mode == _Mode.recover && _code.text.trim().length < 16) {
      setState(() => _error = 'Poora recovery code likhein.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final repo = widget.ledgerRepository;
    try {
      switch (_mode) {
        case _Mode.create:
          await repo.setPin(accessToken: widget.accessToken, pin: pin);
        case _Mode.recover:
          await repo.resetPin(accessToken: widget.accessToken, recoveryCode: _code.text.trim(), newPin: pin);
        case _Mode.check:
          break;
      }
      // A new PIN is checked like any other, which is what opens the window.
      await repo.verifyPin(accessToken: widget.accessToken, pin: pin);
      if (mounted) Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      switch ((e.code, e.details['reason'])) {
        case ('NOT_FOUND', _):
          _switchTo(_Mode.create, error: 'Aapka PIN abhi bana nahi hai. Naya PIN banayein.');
        case ('PIN_INVALID', 'current_pin_required'):
          // A PIN already exists (set from another phone): check it instead.
          _switchTo(_Mode.check, error: 'Aapka PIN pehle se bana hai. Wahi PIN daalein.');
        case ('PIN_INVALID', 'recovery_code_invalid'):
          setState(() => _error = 'Recovery code galat hai.');
        case ('VALIDATION_FAILED', 'no_recovery_code'):
          setState(() => _error = 'Is dukaan ka recovery code server par nahi hai. Neeche '
              '"Code nahi hai" se 24 ghante wala reset shuru karein.');
        case ('PIN_INVALID', _):
          setState(() {
            _pin.clear();
            _error = 'PIN galat hai.';
          });
        case ('PIN_LOCKED', _):
          final seconds = e.details['retry_after_s'];
          final minutes = seconds is int ? (seconds / 60).ceil() : null;
          setState(() => _error = minutes == null
              ? 'Bahut baar galat koshish. Thodi der baad koshish karein.'
              : 'Bahut baar galat koshish. $minutes minute baad koshish karein.');
        default:
          setState(() => _error = e.messageHi);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.';
      });
    }
  }

  /// No PIN and no recovery code: ask for a reset that is allowed after 24
  /// hours, shown on every phone of the shop (F7.4). Once that wait is over,
  /// the new PIN can be set here without the old one.
  Future<void> _resetWithoutCode() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final state = await widget.ledgerRepository.requestPinReset(widget.accessToken);
      if (!mounted) return;
      setState(() => _busy = false);
      if (state.ready) {
        _switchTo(_Mode.create, error: '24 ghante pure hue. Ab naya PIN banayein.');
      } else {
        setState(() => _error = 'Reset ka anurodh darj hua. ${_when(state.effectiveAt)} ke baad '
            'yahan naya PIN bana sakenge. Dukaan ke har phone par yeh dikhega, aur aap ise '
            'kabhi bhi rok sakte hain.');
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.messageHi;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.';
      });
    }
  }

  Widget _field(TextEditingController controller, String label, {bool autofocus = false, bool secret = true}) =>
      TextField(
        controller: controller,
        autofocus: autofocus,
        obscureText: secret,
        keyboardType: secret ? TextInputType.number : TextInputType.visiblePassword,
        textCapitalization: secret ? TextCapitalization.none : TextCapitalization.characters,
        inputFormatters: secret
            ? [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(_mode == _Mode.check ? 8 : 4),
              ]
            : [LengthLimitingTextInputFormatter(40)],
        decoration: InputDecoration(labelText: label),
        onSubmitted: (_) => _busy ? null : _submit(),
      );

  @override
  Widget build(BuildContext context) {
    final (title, hint, action) = switch (_mode) {
      _Mode.check => ('PIN daalein', 'Yeh kaam karne se pehle apna PIN daalein.', 'Aage badhein'),
      _Mode.create => (
          'Naya PIN banayein',
          '4 ankon ka PIN chunein. Yeh helper jodne, phone hatane aur khata ki entry hatane '
              'jaise kaamon ke liye poocha jayega.',
          'PIN banayein'
        ),
      _Mode.recover => (
          'PIN reset karein',
          'Dukaan banate samay mila recovery code likhein, phir naya PIN chunein.',
          'PIN reset karein'
        ),
    };
    return AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(hint, style: const TextStyle(fontSize: 15, color: BahiColors.muted)),
            const SizedBox(height: BahiSpacing.sm),
            if (_mode == _Mode.recover) _field(_code, 'Recovery code', autofocus: true, secret: false),
            _field(_pin, _mode == _Mode.check ? 'PIN' : 'Naya PIN', autofocus: _mode != _Mode.recover),
            if (_mode != _Mode.check) _field(_again, 'PIN dobara'),
            if (_mode == _Mode.recover)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _busy ? null : _resetWithoutCode,
                  child: const Text('Code nahi hai? 24 ghante wala reset'),
                ),
              ),
            if (_mode == _Mode.check)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _busy ? null : () => _switchTo(_Mode.recover),
                  child: const Text('PIN bhool gaye?'),
                ),
              ),
            if (_error != null) ...[
              const SizedBox(height: BahiSpacing.sm),
              Text(_error!, style: const TextStyle(color: BahiColors.moneyOut)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('Rehne dein'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(action),
        ),
      ],
    );
  }
}

/// An ISO timestamp from the server, as the shop's local date and time.
String _when(String iso) {
  final t = DateTime.tryParse(iso)?.toUtc().add(const Duration(hours: 5, minutes: 30));
  if (t == null) return iso;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.day)}/${two(t.month)} ${two(t.hour)}:${two(t.minute)}';
}

/// [_when] for other widgets (the Home banner).
String formatResetTime(String iso) => _when(iso);
