import 'package:material_ui/material_ui.dart';

import 'core/api_client.dart';
import 'core/auth_repository.dart';
import 'core/ledger_repository.dart';
import 'screens/add_customer_screen.dart';
import 'screens/customer_ledger_screen.dart';
import 'screens/customer_list_screen.dart';
import 'screens/dashboard_screen.dart';
import 'screens/login_screen.dart';
import 'screens/record_payment_screen.dart';
import 'screens/record_udhaar_screen.dart';
import 'screens/shop_setup_screen.dart';
import 'screens/welcome_screen.dart';
import 'theme/app_theme.dart';

/// The whole app, today: Welcome, Shop Setup, Login, Dashboard and the
/// khata screens around it (add customer, customer list, customer ledger,
/// record udhaar, record payment).
///
/// As each of the remaining planned screens gets real backend support, it
/// is added here. Nothing is routed to until it does real work — see
/// `docs/PROGRESS.md` for which screen is unblocked by which milestone.
class BahiSaathiApp extends StatefulWidget {
  const BahiSaathiApp({super.key, this.authRepository, this.ledgerRepository});

  final AuthRepository? authRepository;
  final LedgerRepository? ledgerRepository;

  @override
  State<BahiSaathiApp> createState() => _BahiSaathiAppState();
}

class _BahiSaathiAppState extends State<BahiSaathiApp> {
  late final AuthRepository _auth =
      widget.authRepository ?? AuthRepository();
  late final LedgerRepository _ledger =
      widget.ledgerRepository ?? LedgerRepository();

  @override
  void dispose() {
    _auth.dispose();
    _ledger.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BahiSaathi',
      debugShowCheckedModeBanner: false,
      theme: buildBahiTheme(),
      home: _RootNavigator(authRepository: _auth, ledgerRepository: _ledger),
    );
  }
}

enum _Screen {
  welcome,
  login,
  shopSetup,
  dashboard,
  customerList,
  addCustomer,
  customerLedger,
  recordUdhaar,
  recordPayment,
}

/// Where tapping a customer in [CustomerListScreen] leads. The list screen
/// itself does not know or care why it was opened — the dashboard's
/// "Record Udhaar" button (which needs a customer picked first) and its
/// "Sab dekhein" / "View all customers" button both open the same screen,
/// and this field is how the navigator remembers which one asked.
enum _CustomerPickPurpose { viewLedger, recordUdhaar }

/// A plain state-based navigator rather than a routing package: this is
/// still few enough screens that a router would add indirection without
/// buying anything — see the equivalent note this file carried when there
/// were only four.
class _RootNavigator extends StatefulWidget {
  const _RootNavigator({required this.authRepository, required this.ledgerRepository});

  final AuthRepository authRepository;
  final LedgerRepository ledgerRepository;

  @override
  State<_RootNavigator> createState() => _RootNavigatorState();
}

class _RootNavigatorState extends State<_RootNavigator> {
  _Screen _screen = _Screen.welcome;
  String? _phoneForLogin;
  String? _accessTokenForSignedIn;

  String? _selectedCustomerId;
  String? _selectedCustomerName;
  int _selectedCustomerBalancePaise = 0;
  _CustomerPickPurpose _customerPickPurpose = _CustomerPickPurpose.viewLedger;

  @override
  Widget build(BuildContext context) {
    switch (_screen) {
      case _Screen.welcome:
        return WelcomeScreen(
          onGetStarted: (_) => setState(() => _screen = _Screen.login),
        );

      case _Screen.login:
        return LoginScreen(
          authRepository: widget.authRepository,
          initialPhone: _phoneForLogin,
          onBack: () => setState(() => _screen = _Screen.welcome),
          onCreateShop: () => setState(() => _screen = _Screen.shopSetup),
          onSignedIn: (SignInResult result) => setState(() {
            _accessTokenForSignedIn = result.accessToken;
            _screen = _Screen.dashboard;
          }),
        );

      case _Screen.shopSetup:
        return ShopSetupScreen(
          authRepository: widget.authRepository,
          onBack: () => setState(() => _screen = _Screen.login),
          onShopCreated: (phone) => setState(() {
            _phoneForLogin = phone;
            _screen = _Screen.login;
          }),
        );

      case _Screen.dashboard:
        return DashboardScreen(
          authRepository: widget.authRepository,
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          onSignOut: () => setState(() {
            _accessTokenForSignedIn = null;
            _phoneForLogin = null;
            _screen = _Screen.welcome;
          }),
          onAddCustomer: () => setState(() => _screen = _Screen.addCustomer),
          onRecordUdhaarNoCustomerSelected: () => setState(() {
            _customerPickPurpose = _CustomerPickPurpose.recordUdhaar;
            _screen = _Screen.customerList;
          }),
          onViewAllCustomers: () => setState(() {
            _customerPickPurpose = _CustomerPickPurpose.viewLedger;
            _screen = _Screen.customerList;
          }),
        );

      case _Screen.customerList:
        return CustomerListScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          title: _customerPickPurpose == _CustomerPickPurpose.recordUdhaar
              ? 'Udhaar ke liye customer chunein'
              : 'Customers',
          onSelectCustomer: (customer) => setState(() {
            _selectedCustomerId = customer.id;
            _selectedCustomerName = customer.name;
            _selectedCustomerBalancePaise = customer.balancePaise;
            _screen = _customerPickPurpose == _CustomerPickPurpose.recordUdhaar
                ? _Screen.recordUdhaar
                : _Screen.customerLedger;
          }),
          onAddCustomer: () => setState(() => _screen = _Screen.addCustomer),
          onBack: () => setState(() => _screen = _Screen.dashboard),
        );

      case _Screen.addCustomer:
        return AddCustomerScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          onSaved: () => setState(() => _screen = _Screen.dashboard),
          onBack: () => setState(() => _screen = _Screen.dashboard),
        );

      case _Screen.customerLedger:
        return CustomerLedgerScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          customerId: _selectedCustomerId!,
          customerName: _selectedCustomerName!,
          onBack: () => setState(() => _screen = _Screen.dashboard),
          onRecordUdhaar: () => setState(() => _screen = _Screen.recordUdhaar),
          onRecordPayment: () => setState(() => _screen = _Screen.recordPayment),
        );

      case _Screen.recordUdhaar:
        return RecordUdhaarScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          customerId: _selectedCustomerId!,
          customerName: _selectedCustomerName!,
          currentBalancePaise: _selectedCustomerBalancePaise,
          onSaved: () => setState(() => _screen = _Screen.customerLedger),
          onBack: () => setState(() => _screen = _Screen.customerLedger),
        );

      case _Screen.recordPayment:
        return RecordPaymentScreen(
          ledgerRepository: widget.ledgerRepository,
          accessToken: _accessTokenForSignedIn!,
          customerId: _selectedCustomerId!,
          customerName: _selectedCustomerName!,
          currentBalancePaise: _selectedCustomerBalancePaise,
          onSaved: () => setState(() => _screen = _Screen.customerLedger),
          onBack: () => setState(() => _screen = _Screen.customerLedger),
        );
    }
  }
}
