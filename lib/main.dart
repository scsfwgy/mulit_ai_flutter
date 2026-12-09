// AI Link 应用入口：runApp、手表后台入口与应用外壳。
// 聊天主页见 lib/chat/chat_home.dart。

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:mulit_ai_flutter/core/storefront_policy.dart';
import 'package:mulit_ai_flutter/chat/chat_home.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/core/app_preferences.dart';
import 'package:mulit_ai_flutter/core/app_tasks.dart';
import 'package:mulit_ai_flutter/core/sqlite_desktop.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/settings/startup_screen.dart';
import 'package:mulit_ai_flutter/ui/app_task_header.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/watch/watch_chat.dart';
import 'package:umeng_apm_sdk/umeng_apm_sdk.dart';
import 'package:mulit_ai_flutter/core/umeng_diagnostics.dart';
import 'package:mulit_ai_flutter/settings/diagnostics_startup.dart';

bool _assetLicensesRegistered = false;

Future<void> main() async {
  if (UmengDiagnostics.buildEnabled) {
    ApmWidgetsFlutterBinding.ensureInitialized();
  } else {
    WidgetsFlutterBinding.ensureInitialized();
  }
  // 语言偏好会马上读 SQLite。Windows 与 Linux 必须先换成 ffi 工厂。
  await configureDesktopSqlite();
  if (!_assetLicensesRegistered) {
    _assetLicensesRegistered = true;
    LicenseRegistry.addLicense(() async* {
      yield LicenseEntryWithLineBreaks([
        'Luban',
      ], await rootBundle.loadString('assets/licenses/luban.txt'));
      yield LicenseEntryWithLineBreaks([
        'Noto Sans SC',
      ], await rootBundle.loadString('assets/fonts/OFL-NotoSansSC.txt'));
      if (supportsSenseVoice) {
        yield LicenseEntryWithLineBreaks([
          'Silero VAD',
        ], await rootBundle.loadString('assets/licenses/silero-vad.txt'));
        yield LicenseEntryWithLineBreaks([
          'SenseVoiceSmall',
        ], await rootBundle.loadString('assets/licenses/sensevoice-small.txt'));
        yield LicenseEntryWithLineBreaks([
          'sherpa-onnx',
        ], await rootBundle.loadString('assets/licenses/sherpa-onnx.txt'));
        yield LicenseEntryWithLineBreaks([
          'ONNX Runtime',
        ], await rootBundle.loadString('assets/licenses/onnxruntime.txt'));
      }
    });
  }
  assert(() {
    // Inspector paint diagnostics can persist across hot restarts in debug.
    debugPaintBaselinesEnabled = false;
    debugPaintPointersEnabled = false;
    debugPaintSizeEnabled = false;
    debugRepaintRainbowEnabled = false;
    return true;
  }());
  // 文案表必须在首帧之前就绪：启动页在 `AppPreferences.load` 完成前就会渲染，
  // 若此时资源还没载入，页面会先显示裸 key（减少动画时尤其明显）。
  await AppPreferences.instance.loadLocalization();
  await StorefrontPolicy.instance.refresh();
  AppTasks.instance.syncScreenAwake();
  AppLifecycleListener(onResume: AppTasks.instance.syncScreenAwake);
  runApp(const ModelChatApp());
}

@pragma('vm:entry-point')
void watchBackgroundMain() => startWatchWorker();

class ModelChatApp extends StatelessWidget {
  const ModelChatApp({super.key});

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([
      AppPreferences.instance,
      StorefrontPolicy.instance,
      UmengDiagnostics.instance,
    ]),
    builder: (context, _) => MaterialApp(
      navigatorObservers: [
        if (UmengDiagnostics.instance.collecting)
          ApmNavigatorObserver.singleInstance,
      ],
      title: T('AI Link'),
      debugShowCheckedModeBanner: false,
      locale: AppPreferences.instance.locale,
      supportedLocales: AppPreferences.supportedLocales,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: AppPreferences.instance.dark
              ? Brightness.light
              : Brightness.dark,
          systemNavigationBarColor: IosColors.background,
          systemNavigationBarIconBrightness: AppPreferences.instance.dark
              ? Brightness.light
              : Brightness.dark,
          systemNavigationBarContrastEnforced: false,
        ),
        child: CupertinoTheme(
          data: CupertinoThemeData(
            primaryColor: IosColors.blue,
            brightness: AppPreferences.instance.dark
                ? Brightness.dark
                : Brightness.light,
          ),
          child: AppTaskHeader(child: child ?? const SizedBox.shrink()),
        ),
      ),
      theme: ThemeData(
        useMaterial3: false,
        platform: isDesktopApp ? defaultTargetPlatform : TargetPlatform.iOS,
        scaffoldBackgroundColor: IosColors.background,
        primaryColor: IosColors.blue,
        colorScheme: ColorScheme.fromSeed(
          seedColor: IosColors.blue,
          surface: IosColors.surface,
        ),
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: {
            TargetPlatform.android: CupertinoPageTransitionsBuilder(),
            TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          },
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: false,
        platform: isDesktopApp ? defaultTargetPlatform : TargetPlatform.iOS,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: IosColors.background,
        primaryColor: IosColors.blue,
        colorScheme: ColorScheme.fromSeed(
          seedColor: IosColors.blue,
          brightness: Brightness.dark,
          surface: IosColors.surface,
        ),
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: {
            TargetPlatform.android: CupertinoPageTransitionsBuilder(),
            TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          },
        ),
      ),
      themeMode: AppPreferences.instance.themeMode,
      home: DiagnosticsStartup(
        child: StartupScreen(
          initialize: AppPreferences.instance.load,
          homeBuilder: (onReady) => ChatHome(onReady: onReady),
        ),
      ),
    ),
  );
}
