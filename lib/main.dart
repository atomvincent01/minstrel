import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_services.dart';
import 'pages/servers_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Android 15 and later draw behind the status and navigation bars. Do the
  // same on older versions, so every phone looks alike; the pages keep their
  // content clear of the bars.
  unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  await AppServices.init();
  runApp(const MinstrelApp());
}

class MinstrelApp extends StatelessWidget {
  const MinstrelApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF6B4E9B);
    return MaterialApp(
      title: 'Minstrel',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: seed, useMaterial3: true, appBarTheme: _bars(Brightness.light)),
      darkTheme: ThemeData(
          colorSchemeSeed: seed, brightness: Brightness.dark, useMaterial3: true, appBarTheme: _bars(Brightness.dark)),
      home: const ServersPage(),
    );
  }
}

/// Every page's app bar sets the system bars. Flutter's default paints the
/// navigation bar black; keep both bars see-through, as on Android 15.
AppBarTheme _bars(Brightness brightness) => AppBarTheme(
      systemOverlayStyle: (brightness == Brightness.light ? SystemUiOverlayStyle.dark : SystemUiOverlayStyle.light)
          .copyWith(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarContrastEnforced: false,
        systemNavigationBarIconBrightness: brightness == Brightness.light ? Brightness.dark : Brightness.light,
      ),
    );
