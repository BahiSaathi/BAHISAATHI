import 'package:material_ui/material_ui.dart';

import '../core/api_client.dart';
import '../core/auth_repository.dart';
import '../core/business_profile_store.dart';
import '../core/export/reports.dart';
import '../core/ledger_repository.dart';
import '../core/money.dart';
import '../core/recent_activity_store.dart';
import '../core/voice/voice_controller.dart';
import '../core/voice/voice_io.dart';
import '../screens/add_customer_screen.dart';
import '../screens/bills_tab.dart';
import '../screens/business_details_screen.dart';
import '../screens/customer_ledger_screen.dart';
import '../screens/customer_list_screen.dart';
import '../screens/dashboard_screen.dart';
import '../screens/daybook_screen.dart';
import '../screens/expense_screen.dart';
import '../screens/expenses_screen.dart';
import '../screens/invoice_preview_screen.dart';
import '../screens/items_screen.dart';
import '../screens/mock_bill_screen.dart';
import '../screens/more_tab.dart';
import '../screens/new_sale_screen.dart';
import '../screens/parties_tab.dart';
import '../screens/payment_out_screen.dart';
import '../screens/purchase_screen.dart';
import '../screens/record_payment_screen.dart';
import '../screens/record_udhaar_screen.dart';
import '../screens/sale_report_screen.dart';
import '../screens/team_screen.dart';
import '../screens/voice_bill_intro_screen.dart';
import '../screens/voice_chat_screen.dart';
import '../screens/voice_recording_screen.dart';
import 'create_bill_sheet.dart';
import 'export_sheet.dart';
import 'fingerprint_setting.dart';
import 'pin_check.dart';
import 'voice_command_panel.dart';
import 'ui_kit.dart';

/// The app's persistent chrome after sign-in: a bottom [NavigationBar] with
/// Home / Parties / Bills / Items / More over an [IndexedStack] of their tab
/// bodies, so switching tabs is instant and never re-fetches.
///
/// Every other screen pushes onto a nested [Navigator] owned here, so the
/// bottom bar steps aside for it with a real slide transition, and back
/// behaves as a stack.
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.authRepository,
    required this.ledgerRepository,
    required this.accessToken,
    required this.onSignOut,
    this.offerPinSetup = false,
  });

  /// Right after an owner's sign-in with no PIN set: offer to create one
  /// (F7.4). It can be skipped; it is asked for again when an action needs it.
  final bool offerPinSetup;

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;
  final String accessToken;
  final VoidCallback onSignOut;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();

  /// The selected tab. A notifier rather than a `setState` field because the
  /// shell root is the nested Navigator's first route, and a route caches the
  /// page it built — only a listener inside that page sees the change.
  final ValueNotifier<int> _tab = ValueNotifier(0);

  // Session-local stores for what has no backend yet. Held above the tabs so
  // switching tabs never loses anything; deliberately not persisted (no new
  // storage package in this UI-first phase).
  final RecentActivityStore _activity = RecentActivityStore();
  final BusinessProfileStore _profile = BusinessProfileStore();

  /// Bumped after anything is written to the server, so Home and Parties
  /// re-fetch instead of showing a stale balance.
  final ValueNotifier<int> _dataVersion = ValueNotifier(0);

  bool _tutorialSeen = false;

  /// Voice V2: one conversation memory for the whole signed-in session.
  final VoiceConversation _conversation = VoiceConversation();

  /// From the signed-in session: what a helper is shown (the counter view,
  /// F7.4) and which owner-only actions are labelled. Presentation only: the
  /// server and the database enforce the same rules.
  final ValueNotifier<bool> _isOwner = ValueNotifier(false);

  /// This phone's device id, so the team screen will not offer to remove it.
  String? _thisDeviceId;

  @override
  void initState() {
    super.initState();
    widget.authRepository.currentSession().then((session) {
      if (!mounted) return;
      _thisDeviceId = session?.deviceId;
      _isOwner.value = session?.role == 'OWNER';
    });
    if (widget.offerPinSetup) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showPinCheck(
          context,
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          startWithSetup: true,
        );
      });
    }
    // The shop's business details from the server (F6); the More card and the
    // form read them, and a failed load is shown there with a retry.
    _profile.load(widget.ledgerRepository, widget.accessToken);
  }

  void _openBusinessDetails() => showBusinessDetailsSheet(
        context,
        _profile,
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        isOwner: _isOwner.value,
      );

  @override
  void dispose() {
    _tab.dispose();
    _dataVersion.dispose();
    _activity.dispose();
    _isOwner.dispose();
    _profile.dispose();
    super.dispose();
  }

  NavigatorState get _nav => _navKey.currentState!;

  void _push(Widget screen) => _nav.push(MaterialPageRoute(builder: (_) => screen));

  void _replace(Widget screen) => _nav.pushReplacement(MaterialPageRoute(builder: (_) => screen));

  void _pop() => _nav.pop();

  void _popToRoot() => _nav.popUntil((route) => route.isFirst);

  void _changed() => _dataVersion.value++;

  // ------------------------------------------------------------ customers

  void _openAddParty({PartyKind kind = PartyKind.customer}) {
    _push(AddCustomerScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      allowSupplier: true,
      startAsSupplier: kind == PartyKind.supplier,
      onSaved: () {
        _changed();
        _pop();
      },
      onBack: _pop,
    ));
  }

  Widget _udhaarScreen(CustomerSummary customer, int balancePaise, {required VoidCallback onSaved}) {
    return RecordUdhaarScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      customerId: customer.id,
      customerName: customer.name,
      currentBalancePaise: balancePaise,
      onSaved: () {
        _changed();
        onSaved();
      },
      onBack: _pop,
    );
  }

  Widget _paymentScreen(CustomerSummary customer, int balancePaise, {required VoidCallback onSaved}) {
    return RecordPaymentScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      customerId: customer.id,
      customerName: customer.name,
      currentBalancePaise: balancePaise,
      onSaved: () {
        _changed();
        onSaved();
      },
      onBack: _pop,
    );
  }

  void _openCustomerLedger(CustomerSummary customer) {
    _push(CustomerLedgerScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      customerId: customer.id,
      customerName: customer.name,
      isOwner: _isOwner.value,
      onBack: _pop,
      onChanged: _changed,
      // Saving returns to a freshly rebuilt ledger rather than the stale one
      // underneath it: replace the ledger route with a new one.
      onRecordUdhaar: (balance) => _push(_udhaarScreen(customer, balance, onSaved: () {
        _popToRoot();
        _openCustomerLedger(customer);
      })),
      onRecordPayment: (balance) => _push(_paymentScreen(customer, balance, onSaved: () {
        _popToRoot();
        _openCustomerLedger(customer);
      })),
    ));
  }

  /// Pick a customer first, then record udhaar or a payment for them.
  void _pickCustomerThen({required String title, required bool payment}) {
    _push(CustomerListScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      title: title,
      onSelectCustomer: (customer) async {
        // A helper's list carries no balances (counter view, F7.4): the one
        // customer being served is looked up on its own.
        var balance = customer.balancePaise;
        if (balance == null) {
          try {
            balance = (await widget.ledgerRepository.getCustomer(widget.accessToken, customer.id)).balancePaise;
          } catch (_) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Customer ka balance load nahi hua. Dobara koshish karein.')),
              );
            }
            return;
          }
        }
        if (!mounted) return;
        _push(
          payment
              ? _paymentScreen(customer, balance, onSaved: _popToRoot)
              : _udhaarScreen(customer, balance, onSaved: _popToRoot),
        );
      },
      onAddCustomer: _openAddParty,
      onBack: _pop,
    ));
  }

  // ---------------------------------------------------------------- sales

  Widget _newSale({bool voiceFallbackNote = false, bool startWithScan = false}) {
    return NewSaleScreen(
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      voiceFallbackNote: voiceFallbackNote,
      startWithScan: startWithScan,
      onDataChanged: _changed,
      onSaved: (entry) {
        _changed();
        _replace(_invoice(entry));
      },
      onBack: _pop,
    );
  }

  Widget _invoice(ActivityEntry entry) {
    return InvoicePreviewScreen(
      entry: entry,
      profile: _profile,
      onDone: _pop,
      onNewSale: () => _replace(_newSale()),
      onBusinessDetails: _openBusinessDetails,
    );
  }

  /// A sale from a list: the list carries no lines, so fetch the full sale
  /// from the server before showing its invoice.
  void _openSale(String txnId) => _push(_SaleInvoiceRoute(
        load: () => widget.ledgerRepository.getSale(widget.accessToken, txnId),
        builder: (sale) => _invoice(ActivityEntry.fromSale(sale)),
        onBack: _pop,
      ));

  /// One entry from a list as a PDF (D-074). A sale is fetched first: the list
  /// has neither its lines nor the shop details it was issued under.
  Future<void> _share(ActivityEntry entry) async {
    var full = entry;
    if (entry.kind == 'SALE' && entry.postedToLedger) {
      try {
        full = ActivityEntry.fromSale(await widget.ledgerRepository.getSale(widget.accessToken, entry.id));
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Bill load nahi hua. ${loadErrorWords(e)}')),
          );
        }
        return;
      }
    }
    if (!mounted) return;
    await exportReport(
      context,
      full.lines.isEmpty ? receiptReport(full, _profile) : invoiceReport(full, _profile),
    );
  }

  /// Voice V1 (D-057): push-to-talk with a live transcript. It only hears —
  /// after a transcript the way on is the manual form, empty, with the note
  /// that voice did not fill it.
  void _openVoice() {
    final microphone = DeviceMicrophone();
    final controller = VoiceController(
      requestTicket: (languageCode) =>
          widget.ledgerRepository.requestVoiceTicket(widget.accessToken, languageCode: languageCode),
      openSocket: (ticket) async {
        final (uri, headers) = await widget.ledgerRepository.voiceStreamTarget(widget.accessToken, ticket);
        return connectVoiceSocket(uri, headers);
      },
      recorder: microphone,
      permissions: microphone,
    );
    _push(VoiceChatScreen(
      controller: controller,
      ledgerRepository: widget.ledgerRepository,
      accessToken: widget.accessToken,
      conversation: _conversation,
      onClose: _pop,
      onSaved: _changed,
      onNavigate: _voiceNavigate,
      onSpeak: speakText,
    ));
  }

  /// Voice V2: a command that asks to go somewhere ("Ramesh ka khata dikhao",
  /// "Items kholo").
  void _voiceNavigate(VoiceNavigation target) {
    _popToRoot();
    const tabs = {'HOME': 0, 'PARTIES': 1, 'BILLS': 2, 'ITEMS': 3, 'MORE': 4};
    switch (target.screen) {
      case 'KHATA' when target.customerId != null:
        _openCustomerLedger(CustomerSummary(
          id: target.customerId!,
          name: target.customerName ?? '',
          phone: null,
          balancePaise: null,
        ));
      case 'DAYBOOK':
        _openDaybook();
      default:
        _tab.value = tabs[target.screen] ?? 0;
    }
  }

  /// "Add New Sale": the tutorial sheet the first time in a session, then
  /// straight to the voice screen, as in the reference.
  void _addNewSale() => _openVoice(); // Voice V2: straight to the mic (help stays in More)

  void _showTutorial() {
    showBillTutorialSheet(context, onStartVoice: _openVoice, onType: () => _push(_newSale()));
  }

  Future<void> _createBill() async {
    final kind = await showCreateBillSheet(context, isOwner: _isOwner.value);
    if (kind == null || !mounted) return;
    if (kind == kScanBillsChoice) {
      _push(_newSale(startWithScan: true));
      return;
    }
    if (kind == 'SALE') {
      _push(_newSale());
      return;
    }
    if (kind == 'PAYMENT_IN') {
      _pickCustomerThen(title: 'Payment kis se mila?', payment: true);
      return;
    }
    // F4: purchases and Payment Out are real, server-backed screens.
    if (kind == 'PURCHASE') {
      _openPurchase();
      return;
    }
    if (kind == 'PAYMENT_OUT') {
      _openPaymentOut();
      return;
    }
    // F5: expenses are real, server-backed and owner-only.
    if (kind == 'EXPENSE') {
      _openExpense();
      return;
    }
    final type = billTypeFor(kind);
    if (type == null) return;
    _push(MockBillScreen(
      billType: type,
      activityStore: _activity,
      onSaved: _pop,
      onBack: _pop,
    ));
  }

  // ------------------------------------------------- purchases (F4)

  void _saved(String message) {
    _changed();
    _pop();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  void _openPurchase() => _push(PurchaseScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        onSaved: (p) => _saved('Kharid save hui: ₹${formatPaiseAsRupees(p.totalPaise)}'),
        onBack: _pop,
      ));

  void _openPaymentOut([SupplierRecord? supplier]) => _push(PaymentOutScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        isOwner: _isOwner.value,
        supplier: supplier,
        onSaved: () => _saved('Supplier ko payment save hua'),
        onBack: _pop,
      ));

  // ------------------------------------------------------- expenses (F5)

  void _openExpense() => _push(ExpenseScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        isOwner: _isOwner.value,
        onSaved: (e) => _saved('Kharcha save hua: ${e.categoryName} ₹${formatPaiseAsRupees(e.amountPaise)}'),
        onBack: _pop,
      ));

  void _openExpenses() => _push(ExpensesScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        dataVersion: _dataVersion,
        onAddExpense: _openExpense,
        onBack: _pop,
      ));

  // ---------------------------------------------------------------- other

  void _openDaybook() => _push(DaybookScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        activityStore: _activity,
        isOwner: _isOwner.value,
        profile: _profile,
        onBack: _pop,
      ));

  void _openTeam() => _push(TeamScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        thisDeviceId: _thisDeviceId,
        onBack: _pop,
      ));

  void _openSaleReport() => _push(SaleReportScreen(
        ledgerRepository: widget.ledgerRepository,
        accessToken: widget.accessToken,
        onOpenSale: _openSale,
        onShare: _share,
        profile: _profile,
        onBack: _pop,
      ));

  Future<void> _signOut() async {
    await widget.authRepository.signOut();
    widget.onSignOut();
  }

  // ------------------------------------------------------------------ UI

  /// Android's system back reaches the app's ROOT navigator, which holds a
  /// single route — on its own it would pop that and close the app from any
  /// inner screen. [NavigatorPopHandler] hands the gesture to this nested
  /// navigator whenever it can handle it (an inner screen to pop, or a root
  /// that wants to switch to Home), and lets it through to the system only
  /// when the shell is on Home with nothing pushed: that is the one place
  /// where back intentionally leaves the app.
  @override
  Widget build(BuildContext context) {
    return NavigatorPopHandler<Object?>(
      onPopWithResult: (_) => _navKey.currentState?.maybePop(),
      child: Navigator(
        key: _navKey,
        onGenerateRoute: (settings) => MaterialPageRoute(settings: settings, builder: (_) => _shellRoot()),
      ),
    );
  }

  Widget _shellRoot() {
    final tabs = [
      ValueListenableBuilder<bool>(
        valueListenable: _isOwner,
        builder: (context, isOwner, _) => DashboardScreen(
          isOwner: isOwner,
          onScanBill: () => _push(_newSale(startWithScan: true)),
          authRepository: widget.authRepository,
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          dataVersion: _dataVersion,
          onShopLoaded: _profile.seedName,
          onAddCustomer: _openAddParty,
          onRecordUdhaarNoCustomerSelected: () =>
              _pickCustomerThen(title: 'Udhaar ke liye customer chunein', payment: false),
          onViewAllCustomers: () => _tab.value = 1,
          onSelectCustomer: _openCustomerLedger,
          onAddNewSale: _addNewSale,
          onDaybook: _openDaybook,
          onSaleReport: _openSaleReport,
          onPaymentIn: () => _pickCustomerThen(title: 'Payment kis se mila?', payment: true),
          onItems: () => _tab.value = 3,
          onHelp: _showTutorial,
        ),
      ),
      ValueListenableBuilder<bool>(
        valueListenable: _isOwner,
        builder: (context, isOwner, _) => PartiesTab(
          isOwner: isOwner,
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          dataVersion: _dataVersion,
          onSelectCustomer: _openCustomerLedger,
          onSelectSupplier: _openPaymentOut,
          onAddParty: (kind) => _openAddParty(kind: kind),
          onAddNewSale: _addNewSale,
          onScanBill: () => _push(_newSale(startWithScan: true)),
          onChanged: _changed,
        ),
      ),
      ValueListenableBuilder<bool>(
        valueListenable: _isOwner,
        builder: (context, isOwner, _) => BillsTab(
          isOwner: isOwner,
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          dataVersion: _dataVersion,
          activityStore: _activity,
          onCreateBill: _createBill,
          onScanBill: () => _push(_newSale(startWithScan: true)),
          onOpenSale: _openSale,
          onSaleReport: _openSaleReport,
          onShare: _share,
        ),
      ),
      ValueListenableBuilder<bool>(
        valueListenable: _isOwner,
        builder: (context, isOwner, _) => ItemsScreen(
          profile: _profile,
          ledgerRepository: widget.ledgerRepository,
          accessToken: widget.accessToken,
          dataVersion: _dataVersion,
          isOwner: isOwner,
          onDataChanged: _changed,
        ),
      ),
      ValueListenableBuilder<bool>(
        valueListenable: _isOwner,
        builder: (context, isOwner, _) => MoreTab(
          profile: _profile,
          onBusinessDetails: _openBusinessDetails,
          onDaybook: _openDaybook,
          // Owner only (counter view, D-053; D-051; F7.4).
          onSaleReport: isOwner ? _openSaleReport : null,
          onExpenses: isOwner ? _openExpenses : null,
          onTeam: isOwner ? _openTeam : null,
          onHelp: _showTutorial,
          onSignOut: _signOut,
          fingerprintSetting: FingerprintSettingTile(
            ledgerRepository: widget.ledgerRepository,
            accessToken: widget.accessToken,
          ),
        ),
      ),
    ];

    return ValueListenableBuilder<int>(
      valueListenable: _tab,
      // Back on any tab but Home returns to Home first, the usual
      // bottom-navigation convention; only Home lets back leave the app.
      builder: (context, tab, _) => PopScope<Object?>(
        canPop: tab == 0,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _tab.value = 0;
        },
        child: Scaffold(
          body: IndexedStack(index: tab, children: tabs),
          bottomNavigationBar: NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (index) => _tab.value = index,
            destinations: _destinations,
          ),
        ),
      ),
    );
  }
}

/// Loads one sale, then hands it to [builder]; a real loading state and a
/// real error with retry in between — never a blank or a stale invoice.
class _SaleInvoiceRoute extends StatefulWidget {
  const _SaleInvoiceRoute({required this.load, required this.builder, required this.onBack});

  final Future<SaleRecord> Function() load;
  final Widget Function(SaleRecord sale) builder;
  final VoidCallback onBack;

  @override
  State<_SaleInvoiceRoute> createState() => _SaleInvoiceRouteState();
}

class _SaleInvoiceRouteState extends State<_SaleInvoiceRoute> {
  late Future<SaleRecord> _sale = widget.load();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<SaleRecord>(
      future: _sale,
      builder: (context, snapshot) {
        if (snapshot.hasData) return widget.builder(snapshot.data!);
        return Scaffold(
          appBar: AppBar(
            leading: IconButton(
              icon: const Icon(Icons.arrow_back_ios_new_rounded),
              tooltip: 'Back',
              onPressed: widget.onBack,
            ),
            title: const Text('Invoice'),
          ),
          body: Center(
            child: snapshot.hasError
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('Bill load nahi hua.', style: TextStyle(fontSize: 17)),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: () => setState(() {
                          _sale = widget.load();
                        }),
                        child: const Text('Dobara koshish karein'),
                      ),
                    ],
                  )
                : const CircularProgressIndicator(),
          ),
        );
      },
    );
  }
}

const _destinations = [
          NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home_rounded), label: 'Home'),
          NavigationDestination(
            icon: Icon(Icons.people_outline_rounded),
            selectedIcon: Icon(Icons.people_rounded),
            label: 'Parties',
          ),
          NavigationDestination(icon: Icon(Icons.swap_vert_rounded), label: 'Bills'),
          NavigationDestination(
            icon: Icon(Icons.view_in_ar_outlined),
            selectedIcon: Icon(Icons.view_in_ar_rounded),
            label: 'Items',
          ),
          NavigationDestination(
            icon: Icon(Icons.grid_view_outlined),
            selectedIcon: Icon(Icons.grid_view_rounded),
            label: 'More',
          ),
];
