import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';

/// Where a voice command asks the app to go.
class VoiceNavigation {
  const VoiceNavigation(this.screen, {this.customerId, this.customerName});
  final String screen; // HOME, PARTIES, BILLS, ITEMS, DAYBOOK, MORE, KHATA
  final String? customerId;
  final String? customerName;
}

/// The voice session's memory for this app session: the last turns (so "uska",
/// "aur 1 kilo daal" make sense) and the question BahiSaathi is waiting on
/// ("naya customer hai — jod dun?", "bana dun?"). Kept in the app, sent with each turn.
class VoiceConversation {
  final List<Map<String, String>> turns = [];
  Map<String, dynamic>? pending;

  /// The chat as shown on screen (`ChatMessage`s), kept for the whole session.
  final List<Object> messages = [];

  void clear() {
    turns.clear();
    messages.clear();
    pending = null;
  }

  void add(String role, String text) {
    if (text.trim().isEmpty) return;
    turns.add({'role': role, 'text': text});
    while (turns.length > 16) {
      turns.removeAt(0);
    }
  }
}

/// Voice V2 (prototype): understands one transcript and acts on it — never silently.
///
/// The server only PROPOSES (rule 1). Every write is shown and read back here, and is
/// saved only when the user taps "Haan" (rule 5), through the same signed, validated
/// calls the manual screens use, each with its own idempotency key frozen per proposal,
/// so a double tap or a retry never saves twice.
class VoiceCommandPanel extends StatefulWidget {
  const VoiceCommandPanel({
    super.key,
    required this.transcript,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSaved,
    required this.onNavigate,
    required this.onManualEntry,
    required this.conversation,
    this.onSpeak,
  });

  final VoiceConversation conversation;
  final String transcript;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onSaved;
  final void Function(VoiceNavigation target) onNavigate;
  final VoidCallback onManualEntry;
  final void Function(String text)? onSpeak;

  @override
  State<VoiceCommandPanel> createState() => _VoiceCommandPanelState();
}

enum _Stage { thinking, proposal, saving, done, failed }

class _VoiceCommandPanelState extends State<VoiceCommandPanel> {
  _Stage _stage = _Stage.thinking;
  Map<String, dynamic>? _proposal;
  String _message = '';
  late final String _key = newIdempotencyKey();
  late final String _customerKey = newIdempotencyKey();

  @override
  void initState() {
    super.initState();
    _understand();
  }

  void _say(String text) => widget.onSpeak?.call(text);

  /// [reply] is a tapped answer ("haan"/"nahi") to the open question; otherwise the
  /// spoken transcript. Either way it goes through the same understanding.
  Future<void> _understand([String? reply]) async {
    final text = reply ?? widget.transcript;
    final conv = widget.conversation;
    setState(() => _stage = _Stage.thinking);
    try {
      final p = await widget.ledgerRepository.interpretVoice(
        widget.accessToken,
        text,
        history: List.of(conv.turns),
        pending: conv.pending,
      );
      if (!mounted) return;
      conv.add('user', text);
      conv.add('assistant', p['say'] as String? ?? '');
      conv.pending = (p['pending'] as Map?)?.cast<String, dynamic>();
      if (p['kind'] == 'execute') {
        // "Haan" to a read-back the shopkeeper has just seen and heard.
        _proposal = p;
        await _confirm();
        return;
      }
      setState(() {
        _proposal = p;
        _stage = _Stage.proposal;
      });
      _say(p['say'] as String? ?? '');
      if (p['kind'] == 'navigate') {
        final action = (p['action'] as Map?)?.cast<String, dynamic>();
        await Future<void>.delayed(const Duration(milliseconds: 900));
        if (!mounted) return;
        widget.onNavigate(VoiceNavigation(
          p['screen'] as String? ?? 'HOME',
          customerId: p['customer_id'] as String? ?? action?['customer_id'] as String?,
          customerName: action?['customer_name'] as String?,
        ));
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      final reason = e.details['reason'];
      setState(() {
        _stage = _Stage.failed;
        _message = reason == 'llm_not_configured'
            ? 'Samajhne wali service set nahi hai (BAHI_GEMINI_API_KEY). Khud bharein.'
            : reason == 'llm_unavailable'
                ? 'Abhi samajh nahi paaye. Dobara boliye ya khud bharein.'
                : e.messageHi;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _stage = _Stage.failed;
        _message = 'Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.';
      });
    }
  }

  Future<void> _confirm() async {
    final p = _proposal!;
    final intent = p['intent'] as String;
    final a = (p['action'] as Map).cast<String, dynamic>();
    final repo = widget.ledgerRepository;
    final token = widget.accessToken;
    final now = DateTime.now();
    final day = businessDateNowIst();
    setState(() => _stage = _Stage.saving);
    try {
      final done = await runVoiceAction(repo, token, intent, a, key: _key, customerKey: _customerKey);
      widget.conversation.pending = null;
      widget.conversation.add('assistant', done);
      if (!mounted) return;
      setState(() {
        _stage = _Stage.done;
        _message = done;
      });
      _say(done);
      widget.onSaved();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _Stage.failed;
        _message = e.code == 'FORBIDDEN'
            ? 'Yeh kaam sirf dukaan ke maalik kar sakte hain.'
            : 'Save nahi hua: ${e.messageHi}';
      });
    } catch (_) {
      if (!mounted) return;
      // The key stays the same, so "Dobara" can never save twice.
      setState(() {
        _stage = _Stage.failed;
        _message = 'Server se jawab nahi aaya. "Dobara" dabaiye — do baar save nahi hoga.';
      });
    }
  }

  Widget _card({required Widget child, Color? color}) => Card(
        color: color,
        child: Padding(padding: const EdgeInsets.all(BahiSpacing.md), child: child),
      );

  @override
  Widget build(BuildContext context) {
    switch (_stage) {
      case _Stage.thinking:
        return _card(
          child: const Row(children: [
            SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: BahiSpacing.md),
            Expanded(child: Text('Samajh rahe hain…', style: TextStyle(fontSize: 17))),
          ]),
        );
      case _Stage.saving:
        return _card(
          child: const Row(children: [
            SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: BahiSpacing.md),
            Expanded(child: Text('Save ho raha hai…', style: TextStyle(fontSize: 17))),
          ]),
        );
      case _Stage.done:
        return _card(
          color: BahiColors.moneyIn.withValues(alpha: 0.10),
          child: Row(children: [
            const Icon(Icons.check_circle_rounded, color: BahiColors.moneyIn, size: 30),
            const SizedBox(width: BahiSpacing.md),
            Expanded(child: Text(_message, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600))),
          ]),
        );
      case _Stage.failed:
        return _card(
          color: BahiColors.moneyOut.withValues(alpha: 0.08),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(_message, style: const TextStyle(fontSize: 16)),
            const SizedBox(height: BahiSpacing.sm),
            Row(children: [
              if (_proposal != null && _proposal!['kind'] == 'confirm')
                FilledButton(onPressed: _confirm, child: const Text('Dobara')),
              const SizedBox(width: BahiSpacing.sm),
              OutlinedButton(onPressed: widget.onManualEntry, child: const Text('Khud bharein')),
            ]),
          ]),
        );
      case _Stage.proposal:
        return _proposalView();
    }
  }

  Widget _proposalView() {
    final p = _proposal!;
    final kind = p['kind'] as String;
    final say = p['say'] as String? ?? '';
    final action = (p['action'] as Map?)?.cast<String, dynamic>();
    if (kind == 'confirm') {
      final lines = (action?['lines'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
      return _card(
        color: BahiColors.brandTint,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Yeh save hoga', style: TextStyle(fontSize: 14, color: BahiColors.muted)),
          const SizedBox(height: 4),
          Text(say, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
          if (lines.isNotEmpty) ...[
            const SizedBox(height: BahiSpacing.sm),
            for (final l in lines)
              Row(children: [
                Expanded(child: Text('${l['qty']} ${l['unit'] ?? ''}  ${l['description']}')),
                Text('₹${formatPaiseAsRupees(l['line_total_paise'] as int)}',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
              ]),
            const Divider(),
            Row(children: [
              const Expanded(child: Text('Kul', style: TextStyle(fontWeight: FontWeight.w700))),
              Text('₹${formatPaiseAsRupees(action!['total_paise'] as int)}',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            ]),
          ],
          const SizedBox(height: BahiSpacing.md),
          Row(children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: _confirm,
                icon: const Icon(Icons.check_rounded),
                label: const Text('Haan, save karein'),
              ),
            ),
            const SizedBox(width: BahiSpacing.sm),
            OutlinedButton(onPressed: () => _understand('nahi'), child: const Text('Nahi')),
          ]),
          const SizedBox(height: 6),
          const Text('Ya mic dabakar "haan" / "nahi" boliye.',
              style: TextStyle(fontSize: 13, color: BahiColors.muted)),
        ]),
      );
    }
    if (kind == 'ask') {
      return _card(
        color: BahiColors.attention.withValues(alpha: 0.12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Icon(Icons.record_voice_over_rounded, color: BahiColors.brand),
            const SizedBox(width: BahiSpacing.sm),
            Expanded(child: Text(say, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700))),
          ]),
          const SizedBox(height: BahiSpacing.md),
          Row(children: [
            Expanded(
              child: FilledButton(onPressed: () => _understand('haan, jod do'), child: const Text('Haan, jodiye')),
            ),
            const SizedBox(width: BahiSpacing.sm),
            Expanded(
              child: OutlinedButton(onPressed: () => _understand('nahi, sirf bill'), child: const Text('Nahi, sirf bill')),
            ),
          ]),
          const SizedBox(height: 6),
          const Text('Ya mic dabakar jawab boliye.', style: TextStyle(fontSize: 13, color: BahiColors.muted)),
        ]),
      );
    }
    final icon = switch (kind) {
      'answer' => Icons.info_outline_rounded,
      'navigate' => Icons.open_in_new_rounded,
      'refuse' => Icons.block_rounded,
      _ => Icons.help_outline_rounded,
    };
    return _card(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: kind == 'refuse' ? BahiColors.moneyOut : BahiColors.brand),
          const SizedBox(width: BahiSpacing.sm),
          Expanded(child: Text(say, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600))),
        ]),
        if (kind == 'clarify') ...[
          const SizedBox(height: BahiSpacing.sm),
          const Text('Mic dabakar dobara boliye.', style: TextStyle(color: BahiColors.muted)),
        ],
      ]),
    );
  }
}

/// Writes that move money or stock (owner decision, D-062).
const kTapConfirmIntents = {'SALE', 'UDHAAR', 'PAYMENT', 'CLEAR_KHATA', 'ADD_STOCK', 'SET_PRICE'};

/// Whether a spoken "haan" may not save this proposal, so a tap is needed. In
/// hands-free listening anyone near the counter could be heard saying "haan";
/// until voices are calibrated (Phase B), money and stock need a tap there.
/// Push-to-talk and typing are deliberate and keep the spoken "haan".
bool requiresTapConfirm(String intent, {required bool handsFree}) =>
    handsFree && kTapConfirmIntents.contains(intent);

/// Saves one confirmed voice proposal through the usual signed, validated calls and
/// returns what to tell the shopkeeper. [key] (and [customerKey] for a new customer
/// added with it) are frozen per proposal, so a retry can never save twice.
Future<String> runVoiceAction(
  LedgerRepository repo,
  String token,
  String intent,
  Map<String, dynamic> a, {
  required String key,
  required String customerKey,
}) async {
  final now = DateTime.now();
  final day = businessDateNowIst();
  // A name that is not a customer yet: added first (it was in the read-back).
  final newName = a['new_customer_name'] as String?;
  if (newName != null && newName.isNotEmpty && a['customer_id'] == null) {
    final created = await repo.createCustomer(
      accessToken: token,
      name: newName,
      idempotencyKey: customerKey,
    );
    a['customer_id'] = created.customerId;
  }
  String done;
  switch (intent) {
    case 'UDHAAR':
      await repo.recordUdhaar(
        accessToken: token,
        customerId: a['customer_id'] as String,
        amountPaise: a['amount_paise'] as int,
        note: 'Voice',
        occurredAt: now,
        businessDate: day,
        idempotencyKey: key,
      );
      done = '${a['customer_name']} ke khate mein ₹${formatPaiseAsRupees(a['amount_paise'] as int)} udhaar likh diya.';
    case 'PAYMENT':
    case 'CLEAR_KHATA':
      await repo.recordPayment(
        accessToken: token,
        customerId: a['customer_id'] as String,
        amountPaise: a['amount_paise'] as int,
        method: a['method'] as String? ?? 'CASH',
        note: intent == 'CLEAR_KHATA' ? 'Khata clear (voice)' : 'Voice',
        occurredAt: now,
        businessDate: day,
        idempotencyKey: key,
      );
      done = intent == 'CLEAR_KHATA'
          ? '${a['customer_name']} ka khata clear ho gaya.'
          : '${a['customer_name']} se ₹${formatPaiseAsRupees(a['amount_paise'] as int)} mile — likh diya.';
    case 'SALE':
      final lines = (a['lines'] as List).cast<Map<String, dynamic>>();
      final sale = await repo.createSale(
        accessToken: token,
        customerId: a['customer_id'] as String?,
        lines: [
          for (final l in lines)
            SaleLineInput(
              description: l['description'] as String,
              qtyBase: l['qty'] as String,
              unit: l['unit'] as String?,
              unitPricePaise: l['unit_price_paise'] as int,
              productId: l['product_id'] as String?,
            ),
        ],
        cashPaise: a['cash_paise'] as int,
        digitalPaise: a['digital_paise'] as int,
        note: a['note'] as String? ?? 'Voice',
        occurredAt: now,
        businessDate: day,
        idempotencyKey: key,
      );
      done = 'Bill ${sale.billNumber ?? ''} ban gaya: ₹${formatPaiseAsRupees(sale.totalPaise)}.';
    case 'ADD_CUSTOMER':
      await repo.createCustomer(
        accessToken: token,
        name: a['name'] as String,
        phone: a['phone'] as String?,
        idempotencyKey: key,
      );
      done = '${a['name']} customer jud gaye.';
    case 'ADD_ITEM':
      await repo.createProduct(
        accessToken: token,
        name: a['name'] as String,
        unit: a['unit'] as String,
        salePricePaise: a['sale_price_paise'] as int,
        openingStockQty: a['opening_stock'] as String?,
        occurredAt: now,
        businessDate: day,
        idempotencyKey: key,
      );
      done = '${a['name']} Items mein jud gaya.';
    case 'ADD_STOCK':
      await repo.adjustStock(
        accessToken: token,
        productId: a['product_id'] as String,
        reason: 'CORRECTION',
        countedQty: a['counted_qty'] as String,
        note: 'Voice: ${a['added_qty']} aaya',
        occurredAt: now,
        businessDate: day,
        idempotencyKey: key,
      );
      done = '${a['name']} ka stock badh gaya.';
    case 'SET_PRICE':
      await repo.updateProduct(
        accessToken: token,
        productId: a['product_id'] as String,
        changes: {'sale_price_paise': a['sale_price_paise'] as int},
      );
      done = '${a['name']} ka naya daam ₹${formatPaiseAsRupees(a['sale_price_paise'] as int)}.';
    default:
      done = 'Ho gaya.';
  }
  return done;
}
