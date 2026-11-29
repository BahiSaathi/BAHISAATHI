import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../core/business_date.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../theme/app_theme.dart';
import '../widgets/bahi_entity_row.dart';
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
  });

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

  @override
  void initState() {
    super.initState();
    _bootstrap = widget.authRepository.bootstrap(widget.accessToken).then((data) {
      final shop = data['shop'] as Map<String, dynamic>;
      widget.onShopLoaded(shop['name'] as String);
      return data;
    });
    _customers = widget.ledgerRepository.listCustomers(widget.accessToken);
    widget.dataVersion.addListener(_refresh);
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
              return Padding(
                padding: const EdgeInsets.all(BahiSpacing.lg),
                child: Text(
                  'Shop ki jaankari nahi mil payi.\n${snapshot.error}',
                  style: const TextStyle(color: BahiColors.moneyOut, fontSize: 16),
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
                  _salesCard(),
                  const SizedBox(height: BahiSpacing.md),
                  _quickLinks(),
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
              ),
            );
          },
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: BahiActionRow(
        circleIcon: Icons.photo_camera_outlined,
        circleTooltip: 'Bill scan karein',
        onCircle: () => showComingSoon(context, 'Bill scan karna'),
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
      (Icons.bar_chart_rounded, 'Sale Report', BahiColors.brand, widget.onSaleReport),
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
            'Customers load nahi hue.\n${snapshot.error}',
            style: const TextStyle(color: BahiColors.moneyOut, fontSize: 14),
          );
        }
        final due = snapshot.data!.where((c) => c.balancePaise != 0).toList()
          ..sort((a, b) => b.balancePaise.abs().compareTo(a.balancePaise.abs()));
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
                subtitle: customer.phone,
                amountPaise: customer.balancePaise,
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
