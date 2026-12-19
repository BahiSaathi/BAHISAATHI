import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/voice/voice_io.dart' show shareText;
import '../theme/app_theme.dart';
import '../widgets/pin_check.dart';

/// `GET /v1/customers/{id}` + `GET /v1/customers/{id}/ledger`: current
/// balance at top, entries newest-first below, and the two write entry
/// points for this customer.
///
/// Navigating away to record a udhaar/payment and back always rebuilds this
/// screen fresh (`app.dart`'s plain switch-based nav unmounts it while
/// away), so the balance and entry list shown here are never stale after a
/// save — no manual refresh plumbing needed.
///
/// D-073: udhaar that has been paid up, and the payments that paid it, drop out
/// of sight by themselves (the server settles the oldest first); "Chukta entries
/// dikhayein" shows them again.
///
/// F7.6 (D-064): the owner can take back wrong entries — ⋮ → "Galat entry
/// hatayein", tick one or more, read the read-back (what goes and what the balance becomes),
/// then the PIN. Nothing is deleted: the server adds a reversing entry for
/// each. Taken-back entries and their reversals are hidden unless the owner
/// turns on "Hatayi gayi entries dikhayein".
class CustomerLedgerScreen extends StatefulWidget {
  const CustomerLedgerScreen({
    super.key,
    required this.ledgerRepository,
    required this.accessToken,
    required this.customerId,
    required this.customerName,
    required this.onBack,
    required this.onRecordUdhaar,
    required this.onRecordPayment,
    this.isOwner = true,
    this.onChanged,
  });

  /// Entries were taken back here: Home, Bills and the lists refresh their
  /// figures. Without it they kept the old totals until a pull (19 Dec 2026).
  final VoidCallback? onChanged;

  /// A helper sees this customer's balance, not their history (counter view,
  /// D-058): the history is not even requested, and nothing can be taken back.
  final bool isOwner;

  final LedgerRepository ledgerRepository;
  final String accessToken;
  final String customerId;
  final String customerName;
  final VoidCallback onBack;

  /// Carries the balance this screen just fetched, fresh, to whichever
  /// record screen opens next. A caller that instead reused the balance from
  /// an earlier customer-list selection would show a stale predicted balance
  /// on a second write in the same session: found live, on a device, when
  /// recording a payment right after a udhaar showed the read-back predicting
  /// the payment made the shop owe the customer, because it was computed
  /// against the pre-udhaar balance rather than the one on this very screen.
  final void Function(int currentBalancePaise) onRecordUdhaar;
  final void Function(int currentBalancePaise) onRecordPayment;

  @override
  State<CustomerLedgerScreen> createState() => _CustomerLedgerScreenState();
}

class _LedgerData {
  const _LedgerData({required this.detail, required this.entries, this.reminder});
  final CustomerDetail detail;
  final List<LedgerEntry> entries;

  /// C2 (D-067): the owner's reminder draft and how old the dues are; null for a
  /// helper, when nothing is owed, or when it could not be loaded.
  final ReminderDraft? reminder;
}

class _CustomerLedgerScreenState extends State<CustomerLedgerScreen> {
  late Future<_LedgerData> _future;

  /// Choosing entries to take back.
  bool _selecting = false;
  final Set<String> _selected = {};

  /// Show taken-back entries and their reversals too.
  bool _showHidden = false;

  /// Show settled udhaar and the payments that settled it (D-073).
  bool _showSettled = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<_LedgerData> _load() async {
    final detail =
        await widget.ledgerRepository.getCustomer(widget.accessToken, widget.customerId);
    final entries = widget.isOwner
        ? await widget.ledgerRepository.customerLedger(widget.accessToken, widget.customerId)
        : const <LedgerEntry>[];
    ReminderDraft? reminder;
    if (widget.isOwner && detail.balancePaise > 0) {
      try {
        reminder = await widget.ledgerRepository.customerReminder(widget.accessToken, widget.customerId);
      } catch (_) {
        // The khata itself still shows; only the reminder line is missing.
      }
    }
    return _LedgerData(detail: detail, entries: entries, reminder: reminder);
  }

  /// C2 (D-067): read the reminder (rule 5), then the phone's share sheet —
  /// the owner picks WhatsApp / SMS and the contact. Nothing is sent from here.
  Future<void> _remind(String text) async {
    final send = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('${widget.customerName} ko yaad dilayein?'),
        content: Text(text, style: const TextStyle(fontSize: 17)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Nahi')),
          FilledButton.icon(
            icon: const Icon(Icons.send_rounded),
            onPressed: () => Navigator.pop(dialog, true),
            label: const Text('Bhejein'),
          ),
        ],
      ),
    );
    if (send == true) await shareText(text);
  }

  void _reload() => setState(() {
        _future = _load();
        _selecting = false;
        _selected.clear();
      });

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  /// Read-back, then the PIN, then one call for every ticked entry.
  Future<void> _takeBack(_LedgerData data) async {
    final chosen = [for (final e in data.entries) if (_selected.contains(e.txnId)) e];
    if (chosen.isEmpty) return;
    final before = data.detail.balancePaise;
    // Display only: the server's ledger decides, and says the real new balance.
    final after = before - chosen.fold<int>(0, (sum, e) => sum + e.amountPaise);
    final reason = await showDialog<String>(
      context: context,
      builder: (_) => _TakeBackDialog(
        customerName: widget.customerName,
        entries: chosen,
        beforePaise: before,
        afterPaise: after,
      ),
    );
    if (reason == null || !mounted) return;

    // One attempt: the key and the times are frozen, so the retry after the PIN
    // check (or after a lost response) can never take anything back twice.
    final key = newIdempotencyKey();
    final now = DateTime.now();
    final businessDate = businessDateInIst(now);
    setState(() => _busy = true);
    try {
      final result = await runWithPin<ReverseEntriesResult>(
        context,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        action: () => widget.ledgerRepository.reverseEntries(
          accessToken: widget.accessToken,
          customerId: widget.customerId,
          txnIds: [for (final e in chosen) e.txnId],
          reason: reason.isEmpty ? null : reason,
          occurredAt: now,
          businessDate: businessDate,
          idempotencyKey: key,
        ),
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (result == null) return; // PIN cancelled: nothing was taken back
      _say('${result.count == 1 ? '1 entry' : '${result.count} entries'} hata di gayi. '
          '${_balanceWords(result.newBalancePaise)}');
      _reload();
      widget.onChanged?.call();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _say(switch ((e.code, e.details['reason'])) {
        ('ALREADY_REVERSED', _) => 'Inme se kuch entries pehle hi hat chuki hain. List dobara dekhiye.',
        ('VALIDATION_FAILED', 'not_reversible') => 'Yeh entry yahan se nahi hat sakti.',
        ('FORBIDDEN', _) => 'Entries sirf dukaan ke maalik hata sakte hain.',
        _ => 'Entries nahi hati: ${e.messageHi}',
      });
      if (e.code == 'ALREADY_REVERSED') {
        _reload();
        widget.onChanged?.call(); // taken back elsewhere: the totals moved too
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy = false);
      _say('Server se baat nahi ho payi. Entries hatane ke liye internet chahiye — dobara koshish karein.');
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<_LedgerData>(
      future: _future,
      builder: (context, snapshot) {
        final data = snapshot.connectionState == ConnectionState.done ? snapshot.data : null;
        final canChoose = widget.isOwner && data != null && data.entries.any((e) => e.reversible);
        return Scaffold(
          appBar: AppBar(
            leading: IconButton(
              icon: Icon(_selecting ? Icons.close : Icons.arrow_back),
              tooltip: _selecting ? 'Chunna band karein' : 'Back',
              onPressed: _selecting
                  ? () => setState(() {
                        _selecting = false;
                        _selected.clear();
                      })
                  : widget.onBack,
            ),
            title: Text(_selecting
                ? (_selected.isEmpty ? 'Entries chunein' : '${_selected.length} chuni gayi')
                : widget.customerName),
            actions: [
              if (canChoose && !_selecting)
                PopupMenuButton<String>(
                  tooltip: 'Aur',
                  onSelected: (_) => setState(() => _selecting = true),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'take-back', child: Text('Galat entry hatayein')),
                  ],
                ),
            ],
          ),
          bottomNavigationBar: _selecting && data != null
              ? SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.all(BahiSpacing.md),
                    child: FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: BahiColors.moneyOut),
                      onPressed: _selected.isEmpty || _busy ? null : () => _takeBack(data),
                      // Plain text, not a spinner: the PIN dialog may sit on top of it.
                      child: Text(_busy
                          ? 'Hata rahe hain…'
                          : _selected.isEmpty
                              ? 'Hatayein'
                              : 'Hatayein (${_selected.length})'),
                    ),
                  ),
                )
              : null,
          body: _body(context, snapshot),
        );
      },
    );
  }

  Widget _body(BuildContext context, AsyncSnapshot<_LedgerData> snapshot) {
    if (snapshot.connectionState != ConnectionState.done) {
      return const Center(child: CircularProgressIndicator());
    }
    if (snapshot.hasError) {
      return Padding(
        padding: const EdgeInsets.all(BahiSpacing.lg),
        child: Text(
          'Ledger load nahi hua.\n${loadErrorWords(snapshot.error)}',
          style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
        ),
      );
    }
    final data = snapshot.data!;
    final balance = data.detail.balancePaise;
    final positive = balance > 0;
    final zero = balance == 0;
    final color = zero ? Colors.black54 : (positive ? BahiColors.moneyIn : BahiColors.moneyOut);
    final label = zero ? 'Balance' : (positive ? 'Aapko milega' : 'Aapko dena hoga');
    final hiddenCount = data.entries.where((e) => e.hiddenByDefault).length;
    final settledCount = data.entries.where((e) => e.settled).length;
    final shown = [
      for (final e in data.entries)
        // While choosing a wrong entry, a settled one can be the wrong one too.
        if (e.hiddenByDefault ? _showHidden : (_showSettled || _selecting || !e.settled)) e,
    ];

    return Column(
      children: [
        if (!_selecting)
          Padding(
            padding: const EdgeInsets.all(BahiSpacing.lg),
            child: Column(
              children: [
                Text(label, style: const TextStyle(fontSize: 16, color: Colors.black54)),
                const SizedBox(height: BahiSpacing.xs),
                Text(
                  '₹${formatPaiseAsRupees(balance.abs())}',
                  style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                        fontSize: 32,
                        color: color,
                      ),
                ),
                if (data.reminder?.days != null) ...[
                  const SizedBox(height: BahiSpacing.xs),
                  Text(
                    data.reminder!.days == 0
                        ? 'Sabse purana baaki aaj ka'
                        : 'Sabse purana baaki ${data.reminder!.days} din se',
                    style: TextStyle(
                      fontSize: 15,
                      color: data.reminder!.days! > 60 ? BahiColors.moneyOut : BahiColors.muted,
                      fontWeight: data.reminder!.days! > 60 ? FontWeight.w700 : FontWeight.w400,
                    ),
                  ),
                ],
                if (data.reminder?.text != null) ...[
                  const SizedBox(height: BahiSpacing.sm),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      icon: const Icon(Icons.notifications_active_outlined),
                      label: const Text('Yaad dilayein'),
                      onPressed: () => _remind(data.reminder!.text!),
                    ),
                  ),
                ],
                const SizedBox(height: BahiSpacing.md),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => widget.onRecordUdhaar(balance),
                        child: const Text('Record Udhaar'),
                      ),
                    ),
                    const SizedBox(width: BahiSpacing.sm),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => widget.onRecordPayment(balance),
                        child: const Text('Record Payment'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          )
        else
          const Padding(
            padding: EdgeInsets.fromLTRB(BahiSpacing.lg, BahiSpacing.md, BahiSpacing.lg, 0),
            child: Text(
              'Jo entries galat hain unhe chuniye. Saaman wale bill yahan se nahi hatte — '
              'unke liye wapsi (return) hogi.',
              style: TextStyle(fontSize: 15, color: BahiColors.muted),
            ),
          ),
        const Divider(height: 1),
        if (!widget.isOwner)
          const Padding(
            padding: EdgeInsets.all(BahiSpacing.lg),
            child: Text(
              'Is customer ki purani entries dukaan ke maalik dekhte hain.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 16, color: BahiColors.muted),
            ),
          )
        else ...[
          if (settledCount > 0 && !_selecting)
            SwitchListTile(
              value: _showSettled,
              onChanged: (v) => setState(() => _showSettled = v),
              title: Text('Chukta entries dikhayein ($settledCount)'),
            ),
          if (hiddenCount > 0 && !_selecting)
            SwitchListTile(
              value: _showHidden,
              onChanged: (v) => setState(() => _showHidden = v),
              title: Text('Hatayi gayi entries dikhayein ($hiddenCount)'),
            ),
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Text(
                      settledCount > 0 ? 'Hisaab barabar — koi udhaar baaki nahi.' : 'Abhi koi entry nahi hai.',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(BahiSpacing.md),
                    itemCount: shown.length,
                    separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
                    itemBuilder: (context, index) => _entryCard(shown[index]),
                  ),
          ),
        ],
      ],
    );
  }

  Widget _entryCard(LedgerEntry entry) {
    final entryPositive = entry.amountPaise > 0;
    final taken = entry.reversedByTxnId != null;
    final isReversal = entry.kind == 'REVERSAL';
    final faded = taken || isReversal;
    final entryColor = faded ? BahiColors.muted : (entryPositive ? BahiColors.moneyIn : BahiColors.moneyOut);
    final choosable = _selecting && entry.reversible;
    final ticked = _selected.contains(entry.txnId);

    String subtitle;
    String? shownAt;
    if (taken) {
      final who = entry.reversedByName ?? 'Maalik';
      final when = entry.reversedAt == null ? '' : ', ${formatResetTime(entry.reversedAt!)}';
      final why = (entry.reversalReason ?? '').isEmpty ? '' : ' — ${entry.reversalReason}';
      subtitle = 'Hatayi gayi: $who$when$why';
    } else if (isReversal) {
      subtitle = 'Galat entry hatane ke liye ulti entry';
    } else {
      // The note, and under it the shop's date and time (IST) -- never the raw
      // UTC timestamp, which read "2026-12-18T22:33:54…" for an entry made on the 19th.
      subtitle = (entry.note ?? '').trim();
      shownAt = formatResetTime(entry.occurredAt);
    }
    // Part paid: what is left of it, as the server settled it (D-073).
    final left = entry.partlySettled
        ? '₹${formatPaiseAsRupees(entry.amountPaise.abs())} mein se '
            '₹${formatPaiseAsRupees(entry.openPaise.abs())} ${entry.openPaise > 0 ? 'baaki' : 'advance'}'
        : entry.settled
            ? 'Chukta'
            : null;

    return Card(
      child: ListTile(
        leading: _selecting
            ? Checkbox(
                value: ticked,
                onChanged: choosable ? (_) => _toggle(entry) : null,
              )
            : null,
        onTap: choosable ? () => _toggle(entry) : null,
        title: Text(
          taken ? '${_kindLabel(entry.kind)} (hatayi gayi)' : _kindLabel(entry.kind),
          style: TextStyle(color: faded ? BahiColors.muted : null),
        ),
        subtitle: shownAt == null
            ? Text(subtitle)
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (subtitle.isNotEmpty) Text(subtitle),
                  if (left != null)
                    Text(left,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: entry.settled ? BahiColors.muted : BahiColors.ink,
                        )),
                  Text(shownAt, style: const TextStyle(fontSize: 13, color: BahiColors.muted)),
                ],
              ),
        trailing: Text(
          '${entryPositive ? '+' : '-'}₹${formatPaiseAsRupees(entry.amountPaise.abs())}',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: entryColor,
            decoration: taken ? TextDecoration.lineThrough : null,
          ),
        ),
      ),
    );
  }

  void _toggle(LedgerEntry entry) => setState(() {
        if (!_selected.remove(entry.txnId)) _selected.add(entry.txnId);
      });
}

/// The read-back (rule 5): which entries go, what the balance becomes, an
/// optional reason. Pops the reason ('' for none), or null for "Nahi".
class _TakeBackDialog extends StatefulWidget {
  const _TakeBackDialog({
    required this.customerName,
    required this.entries,
    required this.beforePaise,
    required this.afterPaise,
  });

  final String customerName;
  final List<LedgerEntry> entries;
  final int beforePaise;
  final int afterPaise;

  @override
  State<_TakeBackDialog> createState() => _TakeBackDialogState();
}

class _TakeBackDialogState extends State<_TakeBackDialog> {
  final _reason = TextEditingController();

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.entries.length;
    return AlertDialog(
      title: Text(n == 1 ? 'Yeh entry hatayein?' : 'Yeh $n entries hatayein?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final e in widget.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: BahiSpacing.xs),
                child: Text(
                  '${_kindLabel(e.kind)}  ${e.amountPaise > 0 ? '+' : '-'}₹${formatPaiseAsRupees(e.amountPaise.abs())}'
                  '${(e.note ?? '').isEmpty ? '' : '  (${e.note})'}',
                  style: const TextStyle(fontSize: 16),
                ),
              ),
            const SizedBox(height: BahiSpacing.sm),
            Text(
              '${widget.customerName}: ${_balanceWords(widget.beforePaise)} → '
              '${_balanceWords(widget.afterPaise)}',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: BahiSpacing.sm),
            const Text(
              'Entry mitegi nahi: khata mein "Hatayi gayi entries" mein dikhegi, kisne aur kab hatayi ke saath.',
              style: TextStyle(fontSize: 14, color: BahiColors.muted),
            ),
            const SizedBox(height: BahiSpacing.sm),
            TextField(
              controller: _reason,
              maxLength: 200,
              decoration: const InputDecoration(
                labelText: 'Kaaran (zaroori nahi)',
                hintText: 'Jaise: galat customer, galat rakam',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Nahi')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: BahiColors.moneyOut),
          onPressed: () => Navigator.pop(context, _reason.text.trim()),
          child: const Text('Haan, hatayein'),
        ),
      ],
    );
  }
}

/// "Baaki ₹1,300.00" / "Aapko dena ₹50.00" / "Hisaab barabar".
String _balanceWords(int paise) {
  if (paise == 0) return 'Hisaab barabar';
  final amount = '₹${formatPaiseAsRupees(paise.abs())}';
  return paise > 0 ? 'Baaki $amount' : 'Aapko dena $amount';
}

String _kindLabel(String kind) {
  switch (kind) {
    case 'SALE':
      return 'Udhaar';
    case 'PAYMENT_IN':
      return 'Payment';
    case 'OPENING':
      return 'Opening Balance';
    case 'REVERSAL':
      return 'Hatane ki entry';
    default:
      return kind;
  }
}
