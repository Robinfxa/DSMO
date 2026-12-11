// API Demo — the app's home (AGPL-3.0, API Demo patch set for dsh-Go).
//
// Takes 网页模式's place (mode_home.dart, patch 0001): the bundled API Demo page
// in a WebView, served by ApiDemoProxy for the active host, with dsh-Go's own
// system integration around it exactly as WebHome has it — notifications and
// their taps (ChatAlertHost), links, share sheet and launcher entries.
// Decision Q1: dsh-Go's runtime and native layer stay; only the UI is ours.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../links/app_links.dart';
import '../notify/notify_channel.dart' show NotifyTap;
import '../share_code/share_codec.dart' show shareFileExtension;
import '../share_code/share_link.dart' show shareLandingRoutes, shareLinkHost;
import '../state/bots_state.dart' show dsBotTapRoom;
import '../state/hosts_state.dart' show activeHostProvider;
import '../state/update_state.dart' show appUpdateProvider;
import '../ui/bots/bot_alerts.dart' show BotAlertsHost, dsBotTapHandler;
import '../runtime/runtime_state.dart';
import '../state/sessions_state.dart';
import '../state/ui_mode_state.dart' show webOpenProvider;
import '../ui/remote/remote_screen.dart';
import '../ui/notify/chat_alert_host.dart';
import '../ui/web/dsh_web_launcher.dart';
import '../ui/web/web_home.dart' show WebEntryHost;
import '../ui/web/web_target.dart';
import 'bridge.dart';
import 'display_rescue.dart';
import 'proxy.dart';
import 'web_update.dart';

class ApiDemoHome extends ConsumerStatefulWidget {
  const ApiDemoHome({super.key, this.initial});

  /// Where to land first (a switch from the native interface).
  final DshWebTarget? initial;

  @override
  ConsumerState<ApiDemoHome> createState() => _ApiDemoHomeState();
}

class _ApiDemoHomeState extends ConsumerState<ApiDemoHome> with WidgetsBindingObserver {
  WebViewController? _controller;
  ApiDemoBridge? _bridge;
  ApiDemoProxy? _proxy;
  Object? _key;
  String? _error;
  String? _pageSession;
  Completer<bool>? _back;
  DateTime? _pausedAt;

  /// The downloaded page being served (web_update.dart); null: the APK's own.
  ApiDemoWebBundle? _web;

  /// The page has talked to the bridge since its last load.
  bool _alive = false;

  /// Draw the page as a real Android view (hybrid composition) instead of a Flutter texture.
  /// Some phones — Huawei/Honor, older Android — never refresh the texture: the page freezes after
  /// its first frames (DSMO's fade-in stuck part-way; dsh-Go issue 1587's white screen). Decided once.
  bool? _hybrid;

  /// The display mode the person picked in the rescue panel (display_rescue.dart); auto by default.
  WebDisplay _display = WebDisplay.auto;

  /// Huawei / Honor or Android 10 and lower: the phones whose WebView has shown a white or frozen page.
  bool _risky = false;
  String _device = '读不到';
  String? _ua;

  /// The page's recent errors (console and load errors), for the rescue panel.
  final _pageLog = <String>[];
  bool _rescue = false;
  bool _chip = false;
  Timer? _rescueTimer;
  Timer? _chipTimer;

  void _logPage(String line) {
    _pageLog.add(line.length > 300 ? '${line.substring(0, 300)}…' : line);
    if (_pageLog.length > 20) _pageLog.removeAt(0);
  }

  Future<bool> _decideHybrid() async {
    _display = await WebDisplayPrefs.load();
    var risky = false;
    if (Platform.isAndroid) {
      try {
        final info = await const MethodChannel('dsh/diagnostics').invokeMapMethod<String, Object?>('info');
        final d = info?['device'];
        final m = d is Map ? d : const {};
        final maker = '${m['manufacturer'] ?? ''} ${m['brand'] ?? ''}'.toLowerCase();
        final sdk = m['sdkInt'] is int ? m['sdkInt'] as int : 99;
        risky = maker.contains('huawei') || maker.contains('honor') || sdk <= 29;
        _device = '${m['manufacturer'] ?? ''} ${m['model'] ?? ''} · Android ${m['android'] ?? '?'}（SDK $sdk）';
      } catch (e) {
        debugPrint('dsmo-webview device info failed: $e');
      }
    }
    _risky = risky;
    final hybrid = switch (_display) { WebDisplay.texture => false, WebDisplay.hybrid => true, WebDisplay.auto => risky };
    debugPrint('dsmo-webview device="$_device" risky=$risky display=${_display.name} hybrid=$hybrid');
    return hybrid;
  }

  /// After a load: if the page never talks to the bridge, open the rescue panel; on the risky phones,
  /// offer it for a while (a page that runs but isn't drawn can't say so itself).
  void _armRescue(ApiDemoBridge bridge) {
    _rescueTimer?.cancel();
    _chipTimer?.cancel();
    _rescueTimer = Timer(const Duration(seconds: 25), () {
      if (!mounted || !identical(_bridge, bridge) || _alive) return;
      setState(() => _rescue = true);
    });
    if (!_risky) return;
    unawaited(WebDisplayPrefs.confirmed().then((ok) {
      if (ok || !mounted || !identical(_bridge, bridge)) return;
      setState(() => _chip = true);
      _chipTimer = Timer(const Duration(seconds: 30), () {
        if (mounted) setState(() => _chip = false);
      });
    }));
  }

  Future<void> _switchDisplay() async {
    final next = (_hybrid ?? false) ? WebDisplay.texture : WebDisplay.hybrid;
    await WebDisplayPrefs.save(next);
    if (!mounted) return;
    // A new controller and widget in the other mode (the build reopens the page when the key is gone).
    setState(() {
      _display = next;
      _hybrid = next == WebDisplay.hybrid;
      _rescue = false;
      _chip = false;
      _key = null;
    });
  }

  DisplayDiagnostics _diagnostics() => DisplayDiagnostics(
        mode: _display,
        hybrid: _hybrid ?? false,
        alive: _alive,
        device: _device,
        ua: _ua,
        log: List.of(_pageLog),
        page: _web == null ? '安装包里的页面' : '下载的页面 ${_web!.version}',
      );
  Timer? _aliveTimer;

  /// Events for a page that is still loading (a host switch reloads it).
  final _later = <(String, Object?)>[];
  final _off = <VoidCallback>[];

  void _emit(String name, Object? payload, {bool later = false}) {
    final bridge = _bridge;
    if (bridge == null || later) return _later.add((name, payload));
    unawaited(bridge.event(name, payload));
  }

  /// Share codes (dsh-Go's ShareCodeHost), opened by the page's import screen.
  Future<bool> _shareLink(Uri uri) async {
    _emit('share.incoming', {'text': uri.toString(), 'origin': 'link'});
    return true;
  }

  Future<bool> _shareFile(Uri uri) async {
    try {
      final file = File(uri.toFilePath());
      if (await file.length() > 8 * 1024 * 1024) return false;
      _emit('share.incoming', {'text': await file.readAsString(), 'origin': 'file'});
      return true;
    } on Object {
      return false;
    }
  }

  /// A tapped DS Bot notification opens the Bot or group in the page, not dsh-Go's page.
  bool _botTap(NotifyTap tap) {
    final switching = ref.read(activeHostProvider) != tap.host;
    ref.read(activeHostProvider.notifier).select(tap.host);
    Navigator.of(context, rootNavigator: true).popUntil((route) => route.isFirst);
    _emit('bots.open', {'kind': tap.kind == dsBotTapRoom ? 'room' : 'bot', 'id': tap.sessionId}, later: switching);
    return true;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // A phone stays upright, like the chat apps it sits beside; tablets still turn.
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    if (view != null && view.physicalSize.shortestSide / view.devicePixelRatio < 600) {
      unawaited(SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]));
    }
    _pageSession = widget.initial?.sessionId;
    dsBotTapHandler = _botTap;
    final router = ref.read(linkRouterProvider);
    _off
      ..add(router.registerLinkHandler(shareLinkHost, _shareLink))
      ..addAll([for (final route in shareLandingRoutes) router.registerLinkHandler(route, _shareLink)])
      ..add(router.registerFileHandler(shareFileExtension, _shareFile));
    // A notification tap, a launcher recent: the page opens that conversation.
    ref.listenManual(currentSessionProvider, (_, next) {
      if (next == null || next == _pageSession) return;
      _pageSession = next;
      unawaited(_bridge?.event('openSession', {'sessionId': next}));
    });
    // A share or 新对话 from the launcher: a new conversation with the text in the composer.
    ref.listenManual(webOpenProvider, (_, request) {
      if (request == null) return;
      ref.read(webOpenProvider.notifier).taken(request);
      final compose = request.compose;
      unawaited(_bridge?.event('compose', {
        'newSession': request.target.newSession,
        'sessionId': request.target.sessionId,
        'text': compose?.text ?? '',
      }));
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Back to dsh-Go's own: every orientation (its native interface turns).
    unawaited(SystemChrome.setPreferredOrientations(const []));
    if (dsBotTapHandler == _botTap) dsBotTapHandler = null;
    for (final off in _off) {
      off();
    }
    _aliveTimer?.cancel();
    _rescueTimer?.cancel();
    _chipTimer?.cancel();
    _bridge?.dispose();
    unawaited(_proxy?.close());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _pausedAt = DateTime.now();
    if (state == AppLifecycleState.resumed) {
      // Android suspends the page in the background; its socket may be gone.
      final away = _pausedAt == null ? Duration.zero : DateTime.now().difference(_pausedAt!);
      unawaited(_bridge?.event('resumed', {'awayMs': away.inMilliseconds}));
      // An update install waiting on 「安装未知应用」 carries on (dsh-Go's UpdateLaunchCheck does this).
      unawaited(ref.read(appUpdateProvider.notifier).onAppResumed());
      unawaited(_checkWeb());
    }
  }

  /// Starts the proxy and the page for a host (a host switch reloads the page);
  /// the same host's engine coming and going only retargets the proxy, so the
  /// page stays and shows its own engine screens meanwhile.
  Future<void> _open(Object key, Uri? engine, String? token) async {
    if (_key == key) {
      if (_proxy case final proxy?) {
        if (await proxy.retarget(engine, token)) unawaited(_bridge?.event('engine.changed', {'running': engine != null}));
      }
      return;
    }
    _key = key;
    // Opaque, in the app's own colour: a page that fails to draw shows as an empty
    // page (or its error text) instead of a black screen.
    final background = Theme.of(context).scaffoldBackgroundColor;
    final old = _proxy;
    _proxy = null;
    _bridge?.dispose();
    setState(() {
      _controller = null;
      _error = null;
    });
    // The next proxy takes the same port (the page's origin stays the same).
    await old?.close();
    if (!mounted || _key != key) return;
    try {
      // A page downloaded from the repository (web_update.dart) goes first; the APK's is the fallback.
      final web = await ApiDemoWebUpdate.instance.active();
      if (!mounted || _key != key) return;
      _web = web;
      final proxy = ApiDemoProxy(engine: engine, token: token, webRoot: web?.dir);
      await proxy.start();
      if (!mounted || _key != key) return unawaited(proxy.close());
      _proxy = proxy;
      final controller = WebViewController();
      final bridge = ApiDemoBridge(
        ref: ref,
        controller: controller,
        context: () => context,
        onBackResult: (handled) => _back?.complete(handled),
        onAlive: () => _alive = true,
        onWebUpdate: _webUpdate,
        webVersion: () => _web?.version ?? 'apk',
      );
      _bridge = bridge;
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.setBackgroundColor(background);
      // An app page, not a document: no pinch or double-tap zoom (the viewport says so too).
      await controller.enableZoom(false);
      // chrome://inspect works on the installed app (HANDOFF.md › 装好后检查一遍).
      if (controller.platform is AndroidWebViewController) await AndroidWebViewController.enableDebugging(true);
      // The page's own errors reach `adb logcat` (tag flutter, prefix dsmo-page).
      await controller.setOnConsoleMessage((m) {
        if (m.level == JavaScriptLogLevel.error || m.level == JavaScriptLogLevel.warning) {
          debugPrint('dsmo-page ${m.level.name}: ${m.message}');
          if (m.level == JavaScriptLogLevel.error) _logPage(m.message);
        }
      });
      await controller.addJavaScriptChannel('ApiDemoNative', onMessageReceived: (m) => unawaited(bridge.handle(m.message)));
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (req) {
            if (req.url.startsWith(proxy.origin) || req.url == 'about:blank' || req.url.startsWith('about:srcdoc')) {
              return NavigationDecision.navigate;
            }
            // Anything else leaves the app: dshgo:// links to the app router, the rest to the browser.
            final uri = Uri.tryParse(req.url);
            if (uri != null && uri.scheme == 'dshgo') ref.read(appLinksProvider).add(uri);
            return NavigationDecision.prevent;
          },
          onWebResourceError: (error) {
            // No URL here: the first one carries the proxy's per-launch secret.
            debugPrint('dsmo-page load error ${error.errorCode} ${error.errorType?.name} mainFrame=${error.isForMainFrame}: ${error.description}');
            _logPage('加载失败 ${error.errorCode}：${error.description}');
            if ((error.isForMainFrame ?? false) && mounted && identical(_bridge, bridge)) {
              setState(() => _error = '${error.description}（${error.errorCode}）');
            }
          },
          onHttpError: (error) {
            debugPrint('dsmo-page http ${error.response?.statusCode} ${error.request?.uri.path}');
          },
          onPageFinished: (_) {
            if (_pageSession case final id?) unawaited(bridge.event('openSession', {'sessionId': id}));
            unawaited(_checkWeb());
            // The page installs its listeners as it starts; give it a moment.
            Timer(const Duration(milliseconds: 900), () {
              if (!identical(_bridge, bridge)) return;
              for (final (name, payload) in _later) {
                unawaited(bridge.event(name, payload));
              }
              _later.clear();
            });
          },
        ),
      );
      _watchStart(bridge);
      _hybrid ??= await _decideHybrid();
      _pageLog.clear();
      await controller.loadRequest(proxy.entry);
      if (mounted && _key == key) setState(() => _controller = controller);
      _armRescue(bridge);
      // Which WebView this phone has (a white or frozen page is usually its version): into logcat.
      unawaited(Future<void>.delayed(const Duration(seconds: 3), () async {
        try {
          final ua = await controller.runJavaScriptReturningResult('navigator.userAgent');
          _ua = '$ua'.replaceAll('"', '');
          debugPrint('dsmo-webview ua=$ua');
        } catch (_) {}
      }));
    } on Object catch (e) {
      if (mounted && _key == key) setState(() => _error = '$e');
    }
  }

  /// A downloaded page has to talk to the bridge soon after it loads (the page asks
  /// `info` as it starts); one that doesn't is rejected and the APK's page comes back.
  void _watchStart(ApiDemoBridge bridge) {
    _alive = false;
    _aliveTimer?.cancel();
    final web = _web;
    if (web == null) return;
    _aliveTimer = Timer(const Duration(seconds: 20), () async {
      if (_alive || !identical(_bridge, bridge) || !identical(_web, web)) return;
      await ApiDemoWebUpdate.instance.reject(web.version);
      if (!mounted || !identical(_bridge, bridge)) return;
      _web = null;
      _proxy?.webRoot = null;
      _watchStart(bridge);
      await bridge.controller.reload();
    });
  }

  /// Asks the repository for a newer page; the page offers to switch to it (it is used
  /// from the next launch either way).
  Future<void> _checkWeb() async {
    if (!await ApiDemoWebUpdate.instance.check()) return;
    final next = await ApiDemoWebUpdate.instance.active();
    if (next == null || !mounted) return;
    _emit('webUpdate.ready', {'version': next.version});
  }

  Future<Object?> _webUpdate(String method) async {
    final update = ApiDemoWebUpdate.instance;
    switch (method) {
      case 'webUpdate.check':
        final updated = await update.check(force: true);
        return {'updated': updated, 'latest': (await update.active())?.version ?? 'apk', 'serving': _web?.version ?? 'apk'};
      case 'webUpdate.apply':
        final next = await update.active();
        final bridge = _bridge;
        final proxy = _proxy;
        if (next == null || bridge == null || proxy == null) return false;
        _web = next;
        proxy.webRoot = next.dir;
        _watchStart(bridge);
        // After this answer has gone back to the page.
        Timer(const Duration(milliseconds: 150), () => unawaited(bridge.controller.reload()));
        return true;
    }
    return null;
  }

  /// 自救面板的「检查界面更新」：马上问一次仓库（不等五分钟），有新的就下载、换上、重新加载。
  /// 页面在黑屏 / 白屏时自己切不过去（它要等「不碍事」），所以这里由 App 直接换。
  Future<String> _updateFromRescue() async {
    final update = ApiDemoWebUpdate.instance;
    await update.check(force: true);
    final next = await update.active();
    final serving = _web?.version ?? '安装包里的';
    final bridge = _bridge;
    final proxy = _proxy;
    if (next == null || next.version == _web?.version) return '没有更新的界面（现在用的是 $serving）。确定有新版的话，检查网络后再试';
    if (bridge == null || proxy == null || !mounted) return '页面还没准备好，稍后再试';
    _web = next;
    proxy.webRoot = next.dir;
    setState(() {
      _rescue = false;
      _chip = false;
    });
    _pageLog.clear();
    _watchStart(bridge);
    unawaited(bridge.controller.reload());
    _armRescue(bridge);
    return '已换成界面 ${next.version}，正在重新加载';
  }

  Future<bool> _onBack() async {
    final bridge = _bridge;
    if (bridge == null) return false;
    _back = Completer<bool>();
    await bridge.event('back', null);
    return _back!.future.timeout(const Duration(milliseconds: 600), onTimeout: () => false);
  }

  @override
  Widget build(BuildContext context) {
    final access = ref.watch(dshWebAccessProvider);
    final Widget body;
    switch (access) {
      case LocalDshWeb():
        // The page opens whatever the engine is doing: first run, starting,
        // stopped and failed are its own screens (engine.* and setup.* on the bridge).
        final status = ref.watch(localRuntimeProvider.select((s) => s.status));
        final running = status.isRunning && status.baseUrl != null && status.token != null;
        final engine = running ? Uri.parse(status.baseUrl!) : null;
        final token = running ? status.token : null;
        WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_open('local', engine, token)));
        body = _page();
      case SshDshWeb(:final url):
        final token = url.queryParameters['token'] ?? '';
        final engine = url.replace(query: '', path: '');
        final origin = Uri.parse('${engine.scheme}://${engine.authority}');
        WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_open(('ssh', origin.toString()), origin, token)));
        body = _page();
      case RelayDshWeb():
        // Q5: relay hosts are not supported by this frontend (dsh-Go 1.8 opens DSH Web
        // through a relay tunnel; the page doesn't use it yet).
        _key = null;
        body = _Notice(
          title: '这个主机用不了 DSMO',
          message: '经 DSH Remote 中转的主机还不能用 DSMO 的界面，请换成本机引擎或 SSH 主机。',
          action: ('切换主机', () => _push(const RemoteScreen())),
        );
      case NoDshWeb(:final reason):
        _key = null;
        body = _Notice(title: '这个主机用不了 DSMO', message: reason, action: ('切换主机', () => _push(const RemoteScreen())));
    }
    return ChatAlertHost(
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          if (!await _onBack()) await SystemNavigator.pop();
        },
        // BotAlertsHost keeps DS Bot's notifications coming (and its team's Sessions out of the chat alerts).
        child: Stack(fit: StackFit.expand, children: [body, const LinkHost(), const WebEntryHost(), const BotAlertsHost()]),
      ),
    );
  }

  Widget _page() {
    final c = _controller;
    if (_error != null) return _Notice(title: '页面没能打开', message: _error!, action: ('重试', () => setState(() => _key = null)));
    if (c == null) return const ColoredBox(color: Colors.transparent, child: Center(child: CircularProgressIndicator.adaptive()));
    // The Scaffold shrinks the page by the keyboard's height, so the composer stays above it.
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        bottom: false,
        child: _hybrid == true && c.platform is AndroidWebViewController
            ? WebViewWidget.fromPlatformCreationParams(
                params: AndroidWebViewWidgetCreationParams(controller: c.platform as AndroidWebViewController, displayWithHybridComposition: true),
              )
            : WebViewWidget(controller: c),
      ),
    );
    // Drawn by Flutter on top of the page: visible even when the WebView shows nothing.
    void hide() => setState(() {
          _rescue = false;
          _chip = false;
        });
    return Stack(fit: StackFit.expand, children: [
      page,
      if (_chip && !_rescue) RescueChip(onTap: () => setState(() => _rescue = true)),
      if (_rescue)
        RescuePanel(
          info: _diagnostics(),
          onSwitch: () => unawaited(_switchDisplay()),
          onUpdate: _updateFromRescue,
          onReload: () {
            hide();
            final bridge = _bridge;
            if (bridge == null) return;
            _pageLog.clear();
            unawaited(bridge.controller.reload());
            _armRescue(bridge);
          },
          onClose: hide,
          onFine: () {
            hide();
            unawaited(WebDisplayPrefs.confirm());
          },
        ),
    ]);
  }

  /// Until the engine pages are rebuilt in the bundled page (docs/native-pages.md), these open dsh-Go's.
  Future<void> _push(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
}

class _Notice extends StatelessWidget {
  const _Notice({required this.title, required this.message, required this.action});

  final String title;
  final String message;
  final (String, VoidCallback) action;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: Theme.of(context).textTheme.titleMedium, textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text(message, textAlign: TextAlign.center),
                const SizedBox(height: 20),
                FilledButton(onPressed: action.$2, child: Text(action.$1)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
