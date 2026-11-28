import 'package:material_ui/material_ui.dart';

import '../core/auth_repository.dart';
import '../core/items_store.dart';
import '../core/ledger_repository.dart';
import '../core/recent_activity_store.dart';
import '../core/supplier_store.dart';
import '../screens/add_customer_screen.dart';
import '../screens/bill_processing_screen.dart';
import '../screens/bills_tab.dart';
import '../screens/business_details_screen.dart';
import '../screens/customer_ledger_screen.dart';
import '../screens/customer_list_screen.dart';
import '../screens/daybook_screen.dart';
import '../screens/dashboard_screen.dart';
import '../screens/invoice_preview_screen.dart';
import '../screens/items_screen.dart';
import '../screens/more_tab.dart';
import '../screens/new_sale_screen.dart';
import '../screens/parties_tab.dart';
import '../screens/record_payment_screen.dart';
import '../screens/record_udhaar_screen.dart';
import '../screens/sale_report_screen.dart';
import '../screens/voice_bill_intro_screen.dart';
import '../screens/voice_recording_screen.dart';

/// The app's persistent chrome after sign-in: a bottom [NavigationBar] with
/// 5 destinations (Home/Parties/Bills/Items/More) over an [IndexedStack] of
/// their tab bodies — switching tabs never re-triggers a network fetch,
/// since each tab's `FutureBuilder`-backed state stays alive underneath.
///
/// Every screen that used to be its own top-level `_Screen` enum value in
/// `app.dart` (Add Customer, Customer Ledger, Record Udhaar, Record
/// Payment, and the new screens this redesign adds) now pushes onto a
/// nested [Navigator] owned by this widget, so the bottom nav disappears
/// for those screens automatically — their own `Scaffold` has no
/// `bottomNavigationBar` — with a real slide transition instead of a
/// `setState` swap.
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.authRepository,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSignOut,
  });

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onSignOut;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  int _tabIndex = 0;

  // Session-local stores for the screens that have no backend yet. Held
  // here, one level above the tabs, so switching tabs never loses what was
  // added — these intentionally do not survive an app restart (no new
  // storage package in this UI-only phase).
  final RecentActivityStore _activityStore = RecentActivityStore();
  final ItemsStore _itemsStore = ItemsStore();
  final SupplierStore _supplierStore = SupplierStore();

  void _push(Widget screen) =>
      _navKey.currentState!.push(MaterialPageRoute(builder: (_) => screen));

  void _pushReplacement(Widget screen) =>
      _navKey.currentState!.pushReplacement(MaterialPageRoute(builder: (_) => screen));

  void _pop() => _navKey.currentState!.pop();

  void _popToRoot() => _navKey.currentState!.popUntil((route) => route.isFirst);

  void _openCustomerLedger(String customerId, String customerName) {
    _push(CustomerLedgerScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      customerId: customerId,
      customerName: customerName,
      onBack: _pop,
      onRecordUdhaar: (balancePaise) => _push(RecordUdhaarScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        customerId: customerId,
        customerName: customerName,
        currentBalancePaise: balancePaise,
        onSaved: _popToRoot,
        onBack: _pop,
      )),
      onRecordPayment: (balancePaise) => _push(RecordPaymentScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        customerId: customerId,
        customerName: customerName,
        currentBalancePaise: balancePaise,
        onSaved: _popToRoot,
        onBack: _pop,
      )),
    ));
  }

  void _openAddCustomer() {
    _push(AddCustomerScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      onSaved: _popToRoot,
      onBack: _pop,
    ));
  }

  void _openNewSale({bool voiceFallbackNote = false}) {
    _pushReplacementOrPush(
      NewSaleScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        activityStore: _activityStore,
        voiceFallbackNote: voiceFallbackNote,
        onSaved: (customerName, lineSummaries, totalPaise) {
          _pop();
          _push(InvoicePreviewScreen(
            customerName: customerName,
            lineSummaries: lineSummaries,
            totalPaise: totalPaise,
            onDone: _popToRoot,
          ));
        },
        onBack: _pop,
      ),
      replace: voiceFallbackNote,
    );
  }

  void _pushReplacementOrPush(Widget screen, {required bool replace}) {
    if (replace) {
      _pushReplacement(screen);
    } else {
      _push(screen);
    }
  }

  void _openVoiceBillFlow() {
    _push(VoiceBillIntroScreen(
      onBack: _pop,
      onStart: () => _pushReplacement(VoiceRecordingScreen(
        onCancel: _popToRoot,
        onType: () => _openNewSale(),
        onDone: () => _pushReplacement(BillProcessingScreen(
          onFinished: () => _openNewSale(voiceFallbackNote: true),
        )),
      )),
    ));
  }

  void _openDaybook() {
    _push(DaybookScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      activityStore: _activityStore,
      onBack: _pop,
    ));
  }

  void _openSaleReport() {
    _push(SaleReportScreen(activityStore: _activityStore, onBack: _pop));
  }

  void _openBusinessDetails() {
    _push(BusinessDetailsScreen(
      authRepository: widget.authRepository,
      accessToken: widget.accessToken,
      onBack: _pop,
    ));
  }

  Future<void> _signOut() async {
    await widget.authRepository.signOut();
    widget.onSignOut();
  }

  @override
  Widget build(BuildContext context) {
    return Navigator(
      key: _navKey,
      onGenerateRoute: (settings) => MaterialPageRoute(
        settings: settings,
        builder: (_) => _buildShellRoot(context),
      ),
    );
  }

  Widget _buildShellRoot(BuildContext context) {
    final tabs = [
      DashboardScreen(
        authRepository: widget.authRepository,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        onAddCustomer: _openAddCustomer,
        onRecordUdhaarNoCustomerSelected: () => _push(CustomerListScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          title: 'Udhaar ke liye customer chunein',
          onSelectCustomer: (customer) => _push(RecordUdhaarScreen(
            ledgerRepository: widget.ledgerRepository,
            accessToken: widget.accessToken,
            customerId: customer.id,
            customerName: customer.name,
            currentBalancePaise: customer.balancePaise,
            onSaved: _popToRoot,
            onBack: _pop,
          )),
          onAddCustomer: _openAddCustomer,
          onBack: _pop,
        )),
        onViewAllCustomers: () => _push(CustomerListScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          title: 'Customers',
          onSelectCustomer: (customer) => _openCustomerLedger(customer.id, customer.name),
          onAddCustomer: _openAddCustomer,
          onBack: _pop,
        )),
        onSelectCustomer: (customer) => _openCustomerLedger(customer.id, customer.name),
        onNewSale: () => _openNewSale(),
        onVoiceBill: _openVoiceBillFlow,
        onDaybook: _openDaybook,
      ),
      PartiesTab(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        supplierStore: _supplierStore,
        onSelectCustomer: (customer) => _openCustomerLedger(customer.id, customer.name),
        onAddCustomer: _openAddCustomer,
      ),
      BillsTab(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        activityStore: _activityStore,
        onSaleReport: _openSaleReport,
      ),
      ItemsScreen(itemsStore: _itemsStore),
      MoreTab(onBusinessDetails: _openBusinessDetails, onSignOut: _signOut),
    ];

    return Scaffold(
      body: IndexedStack(index: _tabIndex, children: tabs),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (index) => setState(() => _tabIndex = index),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.people_outline), selectedIcon: Icon(Icons.people), label: 'Parties'),
          NavigationDestination(icon: Icon(Icons.receipt_long_outlined), selectedIcon: Icon(Icons.receipt_long), label: 'Bills'),
          NavigationDestination(icon: Icon(Icons.inventory_2_outlined), selectedIcon: Icon(Icons.inventory_2), label: 'Items'),
          NavigationDestination(icon: Icon(Icons.more_horiz), selectedIcon: Icon(Icons.more_horiz), label: 'More'),
        ],
      ),
    );
  }
}
