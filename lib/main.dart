import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  Future<void> _start() async {
    _server = await _serve();
    final c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF05040F))
      ..addJavaScriptChannel('HoptopApp', onMessageReceived: _onShare)
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          if (mounted) setState(() => _ready = true);
        },
        // Oyun dışına hiçbir bağlantı açılmaz.
        onNavigationRequest: (r) => r.url.startsWith('http://127.0.0.1:')
            ? NavigationDecision.navigate
            : NavigationDecision.prevent,
      ));
    await c.loadRequest(Uri.parse('http://127.0.0.1:${_server!.port}/index.html'));
    if (mounted) setState(() => _web = c);
  }

  /// assets/game altındaki dosyaları yalnız bu cihaza (loopback) sunar.
  Future<HttpServer> _serve() async {
    HttpServer? s;
    for (final p in _ports) {
      try {
        s = await HttpServer.bind(InternetAddress.loopbackIPv4, p);
        break;
      } catch (_) {}
    }
    s ??= await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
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
    return ContentType.binary;
  }

  Future<void> _onShare(JavaScriptMessage m) async {
    try {
      final j = jsonDecode(m.message) as Map<String, dynamic>;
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
      _web?.runJavaScript("try{document.dispatchEvent(new Event('visibilitychange'))}catch(e){}");
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _server?.close(force: true);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF05040F),
      body: SafeArea(
        child: Stack(children: [
          if (_web != null) WebViewWidget(controller: _web!),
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
