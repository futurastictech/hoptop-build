import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import 'ads.dart';
import 'net.dart';

/// Oyun tek bir HTML5 tuvali; cihazda, çevrimdışı, yerel bir HTTP sunucusundan
/// açılır. Sabit port: localStorage (rekorlar, ayarlar) kaynağa bağlı olduğu için
/// her açılışta aynı adres gerekir.
const _ports = [47821, 47822, 47823];
const _storeUrl = 'https://play.google.com/store/apps/details?id=com.futurastic.hoptop';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const HoptopApp());
}

class HoptopApp extends StatelessWidget {
  const HoptopApp({super.key});

  @override
  Widget build(BuildContext context) => const MaterialApp(
        title: 'Hoptop',
        debugShowCheckedModeBanner: false,
        home: GamePage(),
      );
}

class GamePage extends StatefulWidget {
  const GamePage({super.key});

  @override
  State<GamePage> createState() => _GamePageState();
}

class _GamePageState extends State<GamePage> with WidgetsBindingObserver {
  WebViewController? _web;
  HttpServer? _server;
  bool _ready = false;
  // yerel ağ yarışı (Bonjour + TCP): oyun HoptopApp kanalından {net:...} komutlarıyla sürer
  // 1.3.4: iOS'ta 1.3.3 TestFlight'ta çöktü, kayıt yok; en güçlü şüpheli Bonjour (nsd). Neden kesinleşene dek
  // yerel ağ yarışı yalnız Android'de açık (iOS'ta hiç başlatılmaz, oyun eş listesini boş görür).
  static final bool _lanOk = !Platform.isIOS;
  late final LanNet _net = LanNet((js) => _web?.runJavaScript(js) ?? Future<void>.value());
  // 8 Ara: ödüllü reklamla devam. Hazır olma durumu oyuna window.__adReady(bool) ile bildirilir.
  late final RewardAds _ads = RewardAds((r) => _js('window.__adReady&&window.__adReady($r)'));

  Future<void> _adStatus() async {
    final p = await _ads.privacyRequired();
    await _js('window.__adReady&&window.__adReady(${_ads.ready});window.__adPrivacy&&window.__adPrivacy($p)');
  }

  Future<void> _js(String code) => _web?.runJavaScript('try{$code}catch(e){}') ?? Future<void>.value();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  Future<void> _start() async {
    _server = await _serve();
    // 8 Ara: müzik <audio> ile akar; dokunuş beklemeden (geri sayım bitince, menüye dönünce) çalabilsin.
    final params = WebViewPlatform.instance is WebKitWebViewPlatform
        ? WebKitWebViewControllerCreationParams(mediaTypesRequiringUserAction: const <PlaybackMediaTypes>{})
        : const PlatformWebViewControllerCreationParams();
    final c = WebViewController.fromPlatformCreationParams(params)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF05040F))
      ..addJavaScriptChannel('HoptopApp', onMessageReceived: _onMessage)
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          if (mounted) setState(() => _ready = true);
          // reklam/onay akışı oyun açıldıktan sonra başlar (açılışı yavaşlatmaz)
          unawaited(_ads.start().then((_) => _adStatus()));
        },
        // Oyun dışına hiçbir bağlantı açılmaz.
        onNavigationRequest: (r) => r.url.startsWith('http://127.0.0.1:')
            ? NavigationDecision.navigate
            : NavigationDecision.prevent,
      ));
    final pl = c.platform;
    if (pl is AndroidWebViewController) await pl.setMediaPlaybackRequiresUserGesture(false);
    await c.loadRequest(Uri.parse('http://127.0.0.1:${_server!.port}/index.html'));
    if (mounted) setState(() => _web = c);
  }

  /// assets/game altındaki dosyaları yalnız bu cihaza (loopback) sunar.
  /// [only]: yalnız bu portu dene (geri dönüşte aynı adres = aynı localStorage).
  Future<HttpServer> _serve({int? only}) async {
    HttpServer? s;
    for (final p in only != null ? [only] : _ports) {
      for (var i = 0; i < (only != null ? 8 : 1) && s == null; i++) {
        try {
          s = await HttpServer.bind(InternetAddress.loopbackIPv4, p);
        } catch (_) {
          if (only != null) await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }
      if (s != null) break;
    }
    s ??= await HttpServer.bind(InternetAddress.loopbackIPv4, only ?? 0);
    // 1.3.2: boştaki bağlantı kapatılmaz. Varsayılan 120 sn sonra kapanınca iOS WebView bayat bağlantıdan
    // istek atıp düşüyordu (uzun oyunun ortasında ilk kez istenen ikon "?" çıkıyordu).
    s.idleTimeout = null;
    s.listen((req) async {
      var path = Uri.decodeComponent(req.uri.path);
      if (path == '/' || path.isEmpty) path = '/index.html';
      if (path.contains('..')) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      try {
        final data = await rootBundle.load('assets/game$path');
        req.response.headers.contentType = _type(path);
        req.response.headers.set('Cache-Control', 'no-cache');
        req.response.add(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      } catch (_) {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    return s;
  }

  ContentType _type(String p) {
    if (p.endsWith('.html')) return ContentType.html;
    if (p.endsWith('.js')) return ContentType('application', 'javascript', charset: 'utf-8');
    if (p.endsWith('.css')) return ContentType('text', 'css', charset: 'utf-8');
    if (p.endsWith('.png')) return ContentType('image', 'png');
    if (p.endsWith('.jpg') || p.endsWith('.jpeg')) return ContentType('image', 'jpeg');
    if (p.endsWith('.json')) return ContentType.json;
    if (p.endsWith('.wav')) return ContentType('audio', 'wav');
    if (p.endsWith('.mp3')) return ContentType('audio', 'mpeg');
    return ContentType.binary;
  }

  /// Oyundan gelen mesajlar: {haptic}, {open}, {net}, ya da paylaşım {text, img}.
  Future<void> _onMessage(JavaScriptMessage m) async {
    Map<String, dynamic> j;
    try {
      j = jsonDecode(m.message) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (j['net'] is String) {
      if (_lanOk) _net.handle(j);
      return;
    }
    final ad = j['ad'];
    if (ad == 'hello') return _adStatus();
    if (ad == 'privacy') {
      await _ads.showPrivacy();
      return _adStatus();
    }
    if (ad == 'show') {
      final ok = await _ads.show();
      return _js('window.__adResult&&window.__adResult($ok)');
    }
    final h = j['haptic'];
    if (h is String) return _haptic(h);
    final url = j['open'];
    if (url is String) return _open(url);
    await _share(j);
  }

  void _haptic(String k) {
    switch (k) {
      case 'select':
        HapticFeedback.selectionClick();
      case 'light':
        HapticFeedback.lightImpact();
      case 'medium':
        HapticFeedback.mediumImpact();
      default:
        HapticFeedback.heavyImpact();
    }
  }

  /// Yalnız bilinen dış adresler açılır (mağaza, gizlilik, destek e-postası).
  Future<void> _open(String url) async {
    final u = Uri.tryParse(url);
    if (u == null) return;
    final ok = (u.scheme == 'https' &&
            const ['apps.apple.com', 'play.google.com', 'futurastictech.github.io'].contains(u.host)) ||
        (u.scheme == 'mailto' && u.path == 'futuristicapps1@gmail.com');
    if (!ok) return;
    try {
      await launchUrl(u, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('open: $e');
    }
  }

  Future<void> _share(Map<String, dynamic> j) async {
    try {
      final text = (j['text'] as String? ?? '').trim();
      final img = j['img'] as String? ?? '';
      final files = <XFile>[];
      final comma = img.indexOf(',');
      if (comma > 0) {
        files.add(XFile.fromData(base64Decode(img.substring(comma + 1)),
            mimeType: 'image/png', name: 'hoptop.png'));
      }
      await SharePlus.instance.share(ShareParams(
        text: text.isEmpty ? null : '$text $_storeUrl',
        files: files,
        fileNameOverrides: files.isEmpty ? null : ['hoptop.png'],
      ));
    } catch (e) {
      debugPrint('share: $e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    // Arka plana geçince oyunun kendi duraklatması çalışsın (visibilitychange).
    if (s == AppLifecycleState.paused) {
      if (_lanOk) _net.handle({'net': 'off'});   // arka planda ağda görünme; oyun öne gelince yeniden açar
      _web?.runJavaScript("try{window.__appBg?window.__appBg(true):document.dispatchEvent(new Event('visibilitychange'))}catch(e){}");
    }
    if (s == AppLifecycleState.resumed) _web?.runJavaScript('try{window.__appBg&&window.__appBg(false)}catch(e){}');
    // iOS askıdaki uygulamanın dinleme soketini geri alabilir (Apple TN2277): dönüşte sunucu ölü kalır,
    // oyunun o andan sonra istediği her görsel "?" olur. Öne gelince sunucuyu aynı portta yeniden kur.
    if (s == AppLifecycleState.resumed) _revive();
  }

  bool _reviving = false;
  Future<void> _revive() async {
    final old = _server;
    if (old == null || _reviving) return;
    _reviving = true;
    try {
      if (await _alive(old.port)) return;
      final port = old.port;
      await old.close(force: true);
      _server = await _serve(only: port);
      debugPrint('sunucu yeniden kuruldu: ${_server!.port}');
      await _web?.runJavaScript('try{window.__revived&&window.__revived()}catch(e){}');
    } catch (e) {
      debugPrint('revive: $e');
    } finally {
      _reviving = false;
    }
  }

  /// Sunucu gerçekten yanıt veriyor mu? (askıdan dönüşte soket ölü olabilir)
  Future<bool> _alive(int port) async {
    final c = HttpClient()..connectionTimeout = const Duration(milliseconds: 800);
    try {
      final req = await c.getUrl(Uri.parse('http://127.0.0.1:$port/index.html')).timeout(const Duration(milliseconds: 900));
      final res = await req.close().timeout(const Duration(milliseconds: 900));
      await res.drain<void>();
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      c.close(force: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _server?.close(force: true);
    if (_lanOk) _net.off();
    _ads.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF05040F),
      body: SafeArea(
        child: Stack(children: [
          // 7 Ara (istek: "çek-koy yapınca sağ-sol bazen algılanmıyor"): dokunuşlar Flutter'ın jest
          // ayıklamasını beklemeden hemen WebView'e gitsin; kaydırmanın başı yutulmasın.
          if (_web != null)
            WebViewWidget(
              controller: _web!,
              gestureRecognizers: {Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer())},
            ),
          if (!_ready)
            const Center(
              child: SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(strokeWidth: 2.5, color: Color(0xFFFFC93C)),
              ),
            ),
        ]),
      ),
    );
  }
}
