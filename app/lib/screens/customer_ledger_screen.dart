import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';

/// `GET /v1/customers/{id}` + `GET /v1/customers/{id}/ledger`: current
/// balance at top, entries newest-first below, and the two write entry
/// points for this customer.
///
/// Navigating away to record a udhaar/payment and back always rebuilds this
/// screen fresh (`app.dart`'s plain switch-based nav unmounts it while
/// away), so the balance and entry list shown here are never stale after a
/// save — no manual refresh plumbing needed.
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
  });

  /// A helper sees this customer's balance, not their history (counter view,
  /// D-058): the history is not even requested.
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
  const _LedgerData({required this.detail, required this.entries});
  final CustomerDetail detail;
  final List<LedgerEntry> entries;
}

class _CustomerLedgerScreenState extends State<CustomerLedgerScreen> {
  late final Future<_LedgerData> _future;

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
    return _LedgerData(detail: detail, entries: entries);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
          onPressed: widget.onBack,
        ),
        title: Text(widget.customerName),
      ),
      body: FutureBuilder<_LedgerData>(
        future: _future,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Padding(
              padding: const EdgeInsets.all(BahiSpacing.lg),
              child: Text(
                'Ledger load nahi hua.\n${snapshot.error}',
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

          return Column(
            children: [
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
              else
              Expanded(
                child: data.entries.isEmpty
                    ? Center(
                        child: Text(
                          'Abhi koi entry nahi hai.',
                          style: Theme.of(context).textTheme.bodyLarge,
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(BahiSpacing.md),
                        itemCount: data.entries.length,
                        separatorBuilder: (_, _) => const SizedBox(height: BahiSpacing.sm),
                        itemBuilder: (context, index) {
                          final entry = data.entries[index];
                          final entryPositive = entry.amountPaise > 0;
                          final entryColor =
                              entryPositive ? BahiColors.moneyIn : BahiColors.moneyOut;
                          return Card(
                            child: ListTile(
                              title: Text(_kindLabel(entry.kind)),
                              subtitle: Text(
                                (entry.note != null && entry.note!.isNotEmpty)
                                    ? entry.note!
                                    : entry.occurredAt,
                              ),
                              trailing: Text(
                                '${entryPositive ? '+' : '-'}₹${formatPaiseAsRupees(entry.amountPaise.abs())}',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: entryColor,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}

String _kindLabel(String kind) {
  switch (kind) {
    case 'SALE':
      return 'Udhaar';
    case 'PAYMENT_IN':
      return 'Payment';
    case 'OPENING':
      return 'Opening Balance';
    default:
      return kind;
  }
}
