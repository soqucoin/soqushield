import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'screens/shell.dart';
import 'screens/splash_pilot_screen.dart';
import 'screens/auth/lock_pilot_screen.dart';
import 'screens/auth/welcome_pilot_screen.dart';
import 'screens/auth/create_account_pilot_screen.dart';
import 'screens/auth/seed_backup_screen.dart';
import 'screens/auth/seed_restore_screen.dart';
import 'screens/auth/risk_disclosure_screen.dart';
import 'screens/auth/store_hold_screen.dart';
import 'screens/home/home_pilot_screen.dart';
import 'screens/activity/activity_pilot_screen.dart';
import 'screens/network/network_screen.dart';
import 'screens/settings/settings_pilot_screen.dart';
import 'screens/wallets/wallets_pilot_screen.dart';
import 'screens/address_book/address_book_screen.dart';
import 'screens/receive/receive_pilot_screen.dart';
import 'screens/send/send_pilot_screen.dart';
import 'screens/guide/guide_screen.dart';
import 'screens/guide/guide_article_screen.dart';
import 'providers/auth_provider.dart' show AuthStatus;
import 'theme/instrument.dart';

final _rootNavigatorKey = GlobalKey<NavigatorState>();
final _shellNavigatorKey = GlobalKey<NavigatorState>();

/// The auth status the router guards every route by. The app keeps it
/// current from the auth provider, and the router re-reads it on each
/// change. The re-read redirects the location at the bottom of the stack
/// only: a route the platform pushes is replaced by the lock screen when
/// the lock lands, and a screen pushed over the lock screen or the splash
/// is not.
final routeAuth = ValueNotifier<AuthStatus?>(null);

/// Where a route may open under [status].
///
/// ⛔ A LOCKED WALLET OPENS NOTHING BUT THE LOCK SCREEN. The platform can
/// name a route while the app runs: on Android the data of a new intent
/// reaches the router as a pushed location, and without this guard it
/// opened that screen over a wallet nobody had unlocked. The splash is the
/// other place a locked wallet may be, since it is what sends it to the
/// lock screen. A status not yet known (the storage check at a cold start)
/// guards nothing for the moments it takes: the lock applies when it
/// resolves, when the router re-reads it, and the app treats a check that
/// has not answered within the router's grace (3 s from the app's start,
/// before the splash's own fallback), or that failed, as locked.
/// A cold start never opens a named route at all: see
/// `overridePlatformDefaultLocation` below.
///
/// ⛔ A DEVICE WITH NO ACCOUNT OPENS THE ONBOARDING SCREENS ALONE: the
/// splash, the welcome screen and the two screens it opens, create and
/// restore ([_onboarding]). Any other location the platform names goes to
/// the welcome screen. The create and restore screens set the status to
/// `authenticated` before they open the phrase screen or the risk
/// disclosure.
@visibleForTesting
String? guardedRedirect(AuthStatus? status, String location) {
  switch (status) {
    case AuthStatus.locked:
      if (location == '/lock' || location == '/splash') return null;
      return '/lock';
    case AuthStatus.noAccount:
      return _onboarding.contains(location) ? null : '/welcome';
    default:
      return null;
  }
}

/// The screens a device with no account may be on: the splash
/// (`initialLocation` below), the welcome screen the splash opens, and the
/// create and restore screens the welcome screen opens.
const _onboarding = {'/splash', '/welcome', '/create-account', '/seed-restore'};

/// The lite wallet's routes: onboarding and lock outside the shell, the seed
/// screens full-screen, the wallet shell (Wallet, Send, Activity, Network
/// under one tab bar), and the pushed screens (Receive, Wallets, the address
/// book, Settings, the Field Manual).
final router = GoRouter(
  navigatorKey: _rootNavigatorKey,
  initialLocation: '/splash',
  // ⛔ Every launch starts at the splash, which routes by the wallet's
  // state. Without this the router takes its first location from the
  // platform: on Android the `route` extra of the launching intent, which
  // any app on the device can set, since the activity is exported. The app
  // declares no deep links, so no launch has a route of its own to honour.
  overridePlatformDefaultLocation: true,
  refreshListenable: routeAuth,
  redirect: (context, state) =>
      guardedRedirect(routeAuth.value, state.matchedLocation),
  routes: [
    // ── Onboarding and lock (outside the shell) ──
    GoRoute(
      path: '/splash',
      builder: (context, state) => _mobileWrap(const SplashPilotScreen()),
    ),
    GoRoute(
      path: '/welcome',
      builder: (context, state) => _mobileWrap(const WelcomePilotScreen()),
    ),
    GoRoute(
      path: '/lock',
      builder: (context, state) => _mobileWrap(const LockPilotScreen()),
    ),
    // The launch could not open the wallet on this device
    // (WalletState.storeHeld): no tab bar, no drawer.
    GoRoute(
      path: '/hold',
      builder: (context, state) => _mobileWrap(const StoreHoldScreen()),
    ),
    GoRoute(
      path: '/create-account',
      builder: (context, state) =>
          _mobileWrap(const CreateAccountPilotScreen()),
    ),

    // ── Seed management (outside the shell, full-screen) ──
    GoRoute(
      path: '/seed-backup',
      builder: (context, state) => _mobileWrap(const SeedBackupScreen()),
    ),
    GoRoute(
      path: '/seed-restore',
      builder: (context, state) => _mobileWrap(const SeedRestoreScreen()),
    ),
    GoRoute(
      path: '/risk-disclosure',
      builder: (context, state) => _mobileWrap(const RiskDisclosureScreen()),
    ),

    // ── The wallet shell: Wallet | Activity | Network | More ──
    // Send sits in the shell so the tab bar persists under it.
    ShellRoute(
      navigatorKey: _shellNavigatorKey,
      builder: (context, state, child) => AppShell(child: child),
      routes: [
        GoRoute(
          path: '/',
          pageBuilder: (context, state) =>
              const NoTransitionPage(child: HomePilotScreen()),
        ),
        GoRoute(
          path: '/send',
          pageBuilder: (context, state) =>
              const NoTransitionPage(child: SendPilotScreen()),
        ),
        GoRoute(
          path: '/activity',
          pageBuilder: (context, state) =>
              const NoTransitionPage(child: ActivityPilotScreen()),
        ),
        GoRoute(
          path: '/network',
          pageBuilder: (context, state) =>
              const NoTransitionPage(child: NetworkPilotScreen()),
        ),
      ],
    ),

    // ── Pushed routes ──
    GoRoute(
      path: '/receive',
      builder: (context, state) => const ReceivePilotScreen(),
    ),
    GoRoute(
      path: '/wallets',
      builder: (context, state) => _mobileWrap(const WalletsPilotScreen()),
    ),
    GoRoute(
      path: '/address-book',
      builder: (context, state) => _mobileWrap(const AddressBookScreen()),
    ),
    GoRoute(
      path: '/settings',
      builder: (context, state) => _mobileWrap(const SettingsPilotScreen()),
    ),

    // Field Manual — the in-app user guide (drawer Help entry).
    GoRoute(
      path: '/guide',
      builder: (context, state) => _mobileWrap(const GuideScreen()),
    ),
    GoRoute(
      path: '/guide/:id',
      builder: (context, state) => _mobileWrap(
          GuideArticleScreen(articleId: state.pathParameters['id'] ?? '')),
    ),
  ],
);

/// Wrap screens in mobile constraint to match AppShell on web.
Widget _mobileWrap(Widget child) {
  return ColoredBox(
    color: Instrument.void0,
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 430),
        child: child,
      ),
    ),
  );
}
