import 'package:firebase_core/firebase_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/theme.dart';
import 'firebase_options.dart';
import 'providers.dart';
import 'screens/main_screen.dart';
import 'screens/splash_screen.dart';
import 'screens/welcome_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  var overrides = <Override>[];
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (e) {
    // Platforms without a Firebase configuration (e.g. Linux desktop) keep
    // accounts and saved places on the device.
    debugPrint('Firebase unavailable ($e); using on-device storage.');
    overrides = localBackendOverrides;
  }
  runApp(ProviderScope(overrides: overrides, child: const SpotWiseApp()));
}

class SpotWiseApp extends StatelessWidget {
  const SpotWiseApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SpotWise',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      themeMode: ThemeMode.light,
      home: const AuthGate(),
    );
  }
}

/// Shows the main screen when someone is signed in, the welcome screen
/// otherwise. Signing in or out invalidates [currentUserProvider], which
/// switches the screen here.
class AuthGate extends ConsumerWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ref.watch(currentUserProvider).when(
          data: (user) =>
              user == null ? const WelcomeScreen() : const MainScreen(),
          loading: () => const SplashScreen(),
          error: (_, __) => const WelcomeScreen(),
        );
  }
}
