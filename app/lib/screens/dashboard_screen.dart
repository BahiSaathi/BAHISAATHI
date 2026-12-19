import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/voice/voice_io.dart' show playAudioB64, speakText, stopAudio;
import '../core/auth_repository.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_entity_row.dart';
import '../widgets/pin_check.dart' show formatResetTime;
import '../widgets/ui_kit.dart';

enum _Period { today, week, month }

/// The Home tab: shop header, a Sales card (today / this week / this month),
/// Quick Links, the customers who owe or are owed money, and the camera +
/// "Add New Sale" action row — the reference layout, on real data.
///
/// Every figure comes from the server: the shop from `GET /v1/bootstrap`,
/// sales from `GET /v1/dashboard/summary` (one call per business date,
/// summed in integer paise for the week and month), customers from
/// `GET /v1/customers`. Each section loads and fails on its own.
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.authRepository,
    required this.ledgerRepository,
    required this.accessToken,
    required this.dataVersion,
    required this.onShopLoaded,
    required this.onAddCustomer,
    required this.onRecordUdhaarNoCustomerSelected,
    required this.onViewAllCustomers,
    required this.onSelectCustomer,
    required this.onAddNewSale,
    required this.onDaybook,
    required this.onSaleReport,
    required this.onPaymentIn,
    required this.onItems,
    required this.onHelp,
    this.isOwner = true,
    this.onScanBill,
  });

  /// Bill scan: opens New Sale and asks for a photo of the bill.
  final VoidCallback? onScanBill;

  /// A helper's Home has no shop totals, no dues list and no Sale Report
  /// (counter view, D-053); those calls are not even made.
  final bool isOwner;

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;
  final String accessToken;

  /// Bumped by the shell after any save, so this tab re-fetches.
  final ValueListenable<int> dataVersion;
  final ValueChanged<String> onShopLoaded;

  final VoidCallback onAddCustomer;

  /// "Udhaar" quick link with no customer in hand — the shell routes
  /// through the customer list first.
  final VoidCallback onRecordUdhaarNoCustomerSelected;
  final VoidCallback onViewAllCustomers;
  final void Function(CustomerSummary customer) onSelectCustomer;
  final VoidCallback onAddNewSale;
  final VoidCallback onDaybook;
  final VoidCallback onSaleReport;
  final VoidCallback onPaymentIn;
  final VoidCallback onItems;
  final VoidCallback onHelp;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _PeriodTotals {
  const _PeriodTotals(this.total, this.moneyIn, this.moneyOut);
  final int total;
  final int moneyIn;
  final int moneyOut;
}

class _DashboardScreenState extends State<DashboardScreen> {
  late Future<Map<String, dynamic>> _bootstrap;
  late Future<List<CustomerSummary>> _customers;
  final Map<_Period, Future<_PeriodTotals>> _totals = {};
  _Period _period = _Period.today;

  Future<Map<String, dynamic>> _loadBootstrap() =>
      widget.authRepository.bootstrap(widget.accessToken).then((data) {
        final shop = data['shop'] as Map<String, dynamic>;
        widget.onShopLoaded(shop['name'] as String);
        return data;
      });

  bool _cancelling = false;

  /// The owner stops a pending PIN reset they did not ask for (F7.4).
  Future<void> _cancelPinReset() async {
    setState(() => _cancelling = true);
    try {
      await widget.ledgerRepository.cancelPinReset(widget.accessToken);
      if (!mounted) return;
      setState(() => _bootstrap = _loadBootstrap());
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Reset roka nahi ja saka. Internet dekh kar dobara koshish karein.')),
        );
      }
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  /// A pending no-code PIN reset is shown on every phone of the shop (F7.4),
  /// so a reset nobody asked for is noticed; only the owner can stop it.
  Widget _pinResetBanner(PinResetState reset) {
    return Card(
      color: BahiColors.moneyOut.withValues(alpha: 0.08),
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Maalik ka PIN reset hone wala hai',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: BahiColors.moneyOut),
            ),
            const SizedBox(height: BahiSpacing.xs),
            Text(
              widget.isOwner
                  ? '${formatResetTime(reset.effectiveAt)} ke baad bina purane PIN ke naya PIN ban sakega. '
                      'Agar yeh aapne nahi kiya, abhi rokein.'
                  : '${formatResetTime(reset.effectiveAt)} ke baad lagu hoga. Agar maalik ne yeh nahi '
                      'kiya, unhe turant batayein.',
              style: const TextStyle(fontSize: 15),
            ),
            if (widget.isOwner) ...[
              const SizedBox(height: BahiSpacing.sm),
              OutlinedButton(
                onPressed: _cancelling ? null : _cancelPinReset,
                child: const Text('Reset rokein'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _bootstrap = _loadBootstrap();
    _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
    _loadAgeing();
    widget.dataVersion.addListener(_refresh);
  }

  /// C2 (D-067): how old each customer's unpaid udhaar is — owner only, like
  /// the dues list itself. A failure only leaves the "X din se" lines out.
  Map<String, DueAgeing> _ageing = const {};

  void _loadAgeing() {
    if (!widget.isOwner) return;
    widget.ledgerRepository.duesAgeing(widget.accessToken).then((ageing) {
      if (mounted) setState(() => _ageing = ageing);
    }, onError: (_) {});
  }

  /// The shell learns the role just after the first build: an owner's ageing is
  /// asked for then, or "N din se baaki" stayed away until a refresh (19 Dec 2026).
  @override
  void didUpdateWidget(DashboardScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isOwner && !oldWidget.isOwner) _loadAgeing();
  }

  @override
  void dispose() {
    widget.dataVersion.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    setState(() {
      _totals.clear();
      _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
    });
    _loadAgeing();
  }

  Future<_PeriodTotals> _totalsFor(_Period period) {
    return _totals.putIfAbsent(period, () async {
      final days = switch (period) {
        _Period.today => 1,
        _Period.week => 7,
        _Period.month => istCalendarToday().day,
      };
      final summaries = await Future.wait([
        for (final date in businessDatesBackIst(days))
          widget.ledgerRepository.dashboardSummary(widget.accessToken, date),
      ]);
      return _PeriodTotals(
        summaries.fold(0, (s, d) => s + d.totalPaise),
        summaries.fold(0, (s, d) => s + d.moneyInPaise),
        summaries.fold(0, (s, d) => s + d.moneyOutPaise),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: FutureBuilder<Map<String, dynamic>>(
          future: _bootstrap,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              // Plain words and a way out -- never the raw exception text.
              return Padding(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Shop ki jaankari nahi mil payi. Internet dekh kar dobara koshish karein.',
                      style: TextStyle(color: BahiColors.moneyOut, fontSize: 16),
                    ),
                    const SizedBox(height: BahiSpacing.md),
                    OutlinedButton(
                      // A block body: an arrow would hand setState the Future.
                      onPressed: () => setState(() {
                        _bootstrap = _loadBootstrap();
                      }),
                      child: const Text('Dobara koshish karein'),
                    ),
                  ],
                ),
              );
            }
            final shopName = (snapshot.data!['shop'] as Map<String, dynamic>)['name'] as String;
            return RefreshIndicator(
              onRefresh: () async => _refresh(),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(BahiSpacing.md, BahiSpacing.sm, BahiSpacing.md, 110),
                children: [
                  _header(shopName),
                  const SizedBox(height: BahiSpacing.md),
                  if (PinResetState.fromJson(snapshot.data!['pin_reset']) case final reset?) ...[
                    _pinResetBanner(reset),
                    const SizedBox(height: BahiSpacing.md),
                  ],
                  widget.isOwner ? _salesCard() : _counterCard(),
                  const SizedBox(height: BahiSpacing.md),
                  _quickLinks(),
                  if (widget.isOwner) ...[
                  const SizedBox(height: BahiSpacing.lg),
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Udhaar wale customers',
                          style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                        ),
                      ),
                      TextButton(onPressed: widget.onViewAllCustomers, child: const Text('Sab dekhein')),
                    ],
                  ),
                  const SizedBox(height: BahiSpacing.xs),
                  _dueCustomers(),
                  ],
                ],
              ),
            );
          },
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: BahiActionRow(
        circleIcon: Icons.photo_camera_outlined,
        circleTooltip: 'Bill scan karein',
        onCircle: widget.onScanBill ?? () => showComingSoon(context, 'Bill scan karna'),
        pillIcon: Icons.mic_none_rounded,
        pillLabel: 'Add New Sale',
        onPill: widget.onAddNewSale,
      ),
    );
  }

  Widget _header(String shopName) {
    return Row(
      children: [
        CircleAvatar(
          radius: 26,
          backgroundColor: BahiColors.brand,
          child: Text(
            shopName.isEmpty ? '?' : shopName.characters.first.toUpperCase(),
            style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w700),
          ),
        ),
        const SizedBox(width: BahiSpacing.md),
        Expanded(
          child: Text(
            shopName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700, color: BahiColors.ink),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.help_outline_rounded),
          tooltip: 'Bill banana seekhein',
          onPressed: widget.onHelp,
        ),
      ],
    );
  }

  Widget _counterCard() {
    return const Card(
      child: Padding(
        padding: EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Counter', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            SizedBox(height: BahiSpacing.xs),
            Text(
              'Aap bikri, udhaar aur payment likh sakte hain. Dukaan ki kul bikri '
              'aur sabka baaki hisaab maalik dekhte hain.',
              style: TextStyle(fontSize: 16, color: BahiColors.muted),
            ),
          ],
        ),
      ),
    );
  }

  /// Charan C: "Hisaab suniye" — the server's sentence for today, shown and
  /// spoken (Sarvam's voice through the backend; the phone's own if that fails).
  Future<void> _hearBriefing() async {
    // "This week" on the card is heard as the week (D-076).
    final week = _period == _Period.week;
    final String text;
    try {
      text = await widget.ledgerRepository.briefing(widget.accessToken, day: week ? 'week' : 'today');
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.messageHi)));
      }
      return;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Server se baat nahi ho payi. Internet dekh kar dobara koshish karein.')));
      }
      return;
    }
    if (!mounted) return;
    unawaited(_speak(text));
    await showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(week ? 'Is hafte ka hisaab' : 'Aaj ka hisaab'),
        scrollable: true,
        content: Text(text, style: const TextStyle(fontSize: 18)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Theek hai')),
        ],
      ),
    );
    await stopAudio();
  }

  Future<void> _speak(String text) async {
    try {
      final audio = await widget.ledgerRepository.speakAudio(widget.accessToken, text);
      if (await playAudioB64(audio)) return;
    } catch (_) {
      // No voice key or no network: the phone's own voice below.
    }
    await speakText(text);
  }

  Widget _salesCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: FutureBuilder<_PeriodTotals>(
          future: _totalsFor(_period),
          builder: (context, snapshot) {
            final totals = snapshot.data;
            final loading = snapshot.connectionState != ConnectionState.done;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text('Sales', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                    ),
                    // Charan C: the day's hisaab, spoken (owner only: this card is).
                    IconButton(
                      tooltip: 'Hisaab suniye',
                      icon: const Icon(Icons.volume_up_rounded, color: BahiColors.brand),
                      onPressed: _hearBriefing,
                    ),
                    if (snapshot.hasError)
                      const Text('Load nahi hua', style: TextStyle(color: BahiColors.moneyOut))
                    else if (loading)
                      const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    else ...[
                      const Icon(Icons.trending_up_rounded, color: BahiColors.brand),
                      const SizedBox(width: 6),
                      Text(
                        '₹${formatPaiseAsRupees(totals!.total)}',
                        style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: BahiColors.brand),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: BahiSpacing.md),
                BahiSegmentedPills<_Period>(
                  options: const {
                    _Period.today: 'Today',
                    _Period.week: 'This week',
                    _Period.month: 'This month',
                  },
                  selected: _period,
                  onChanged: (p) => setState(() => _period = p),
                ),
                if (totals != null && !loading) ...[
                  const SizedBox(height: BahiSpacing.md),
                  Row(
                    children: [
                      Expanded(child: _miniStat('Money In', totals.moneyIn, BahiColors.moneyIn)),
                      const SizedBox(width: BahiSpacing.sm),
                      Expanded(child: _miniStat('Money Out', totals.moneyOut, BahiColors.moneyOut)),
                    ],
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _miniStat(String label, int paise, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 14, color: BahiColors.muted)),
          const SizedBox(height: 2),
          Text(
            '₹${formatPaiseAsRupees(paise)}',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: color),
          ),
        ],
      ),
    );
  }

  Widget _quickLinks() {
    final links = <(IconData, String, Color, VoidCallback)>[
      (Icons.menu_book_rounded, 'Daybook', BahiColors.brand, widget.onDaybook),
      if (widget.isOwner) (Icons.bar_chart_rounded, 'Sale Report', BahiColors.brand, widget.onSaleReport),
      (Icons.person_add_alt_1_rounded, 'Add Customer', BahiColors.brand, widget.onAddCustomer),
      (Icons.south_west_rounded, 'Payment In', BahiColors.moneyIn, widget.onPaymentIn),
      (Icons.north_east_rounded, 'Udhaar', BahiColors.moneyOut, widget.onRecordUdhaarNoCustomerSelected),
      (Icons.inventory_2_outlined, 'Items', BahiColors.brand, widget.onItems),
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(BahiSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Quick Links', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: BahiSpacing.md),
            GridView.count(
              crossAxisCount: 3,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: BahiSpacing.sm,
              childAspectRatio: 1.05,
              children: [
                for (final (icon, label, tint, onTap) in links)
                  InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: onTap,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        BahiIconTile(icon: icon, tint: tint, size: 52),
                        const SizedBox(height: 6),
                        Text(
                          label,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 14, color: BahiColors.ink),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _dueCustomers() {
    return FutureBuilder<List<CustomerSummary>>(
      future: _customers,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: BahiSpacing.md),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasError) {
          return Text(
            'Customers load nahi hue.\n${loadErrorWords(snapshot.error)}',
            style: const TextStyle(color: BahiColors.moneyOut, fontSize: 14),
          );
        }
        // Only the owner's list carries balances (counter view, F7.4).
        final due = snapshot.data!.where((c) => (c.balancePaise ?? 0) != 0).toList()
          ..sort((a, b) => b.balancePaise!.abs().compareTo(a.balancePaise!.abs()));
        final top = due.take(5).toList();
        if (top.isEmpty) {
          return const Card(
            child: Padding(
              padding: EdgeInsets.all(BahiSpacing.lg),
              child: Text(
                'Koi udhaar baki nahi hai.',
                style: TextStyle(fontSize: 16, color: BahiColors.muted),
              ),
            ),
          );
        }
        return Column(
          children: [
            for (final customer in top) ...[
              BahiEntityRow(
                title: customer.name,
                subtitle: switch (_ageing[customer.id]) {
                  final age? => age.days == 0 ? 'Aaj se baaki' : '${age.days} din se baaki',
                  null => customer.phone,
                },
                subtitleColor: (_ageing[customer.id]?.overdue ?? false) ? BahiColors.moneyOut : null,
                amountPaise: customer.balancePaise!,
                positiveLabel: "You'll Get",
                negativeLabel: "You'll Give",
                onTap: () => widget.onSelectCustomer(customer),
              ),
              const SizedBox(height: BahiSpacing.sm),
            ],
          ],
        );
      },
    );
  }
}
