import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:nsd/nsd.dart' as nsd;

/// Yerel ağ yarışı (5 Ara 2026): aynı Wi-Fi'daki Hoptop'lar birbirini Bonjour/NSD ile bulur
/// (`_hoptop._tcp`), sonra doğrudan TCP ile satır satır JSON konuşur. Sunucu yok, internet yok;
/// takma ad yalnız aynı ağdaki öbür telefona gider.
///
/// Oyundan gelen komutlar (HoptopApp kanalı):
///   {net:'on', adv, id, nick, ch}  → dinle; adv=true ise ağda görün + ötekileri ara (yalnız menüde)
///   {net:'send', to, m}            → m'yi o oyuncuya gönder
///   {net:'off'}                    → her şeyi kapat (uygulama arka plana geçince de)
/// Oyuna gidenler: window.__net({t:'peers', list}), {t:'msg', m}, {t:'err', id}, {t:'gone', id}
class LanNet {
  LanNet(this._js);

  final Future<void> Function(String js) _js;
  static const _type = '_hoptop._tcp';
  static const _maxLine = 4096;

  String _id = '', _nick = '', _ch = '', _gr = '';
  bool _adv = false;
  ServerSocket? _srv;
  nsd.Registration? _reg;
  nsd.Discovery? _disc;
  final _peers = <String, _Peer>{};
  final _socks = <String, Socket>{};
  final _all = <Socket>{};
  final _connecting = <String, Future<Socket?>>{};
  Future<void> _queue = Future.value();

  /// Komutlar sırayla işlenir (kayıt/arama yarıda kalmasın).
  void handle(Map<String, dynamic> j) {
    _queue = _queue.then((_) => _handle(j)).catchError((Object e) => debugPrint('net: $e'));
  }

  Future<void> _handle(Map<String, dynamic> j) async {
    switch (j['net']) {
      case 'on':
        await _on(_str(j['id'], 16), _str(j['nick'], 14), _str(j['ch'], 16), j['adv'] == true, '${j['gr'] is int ? j['gr'] : ''}');
      case 'send':
        final m = j['m'];
        if (m is Map) await _send(_str(j['to'], 16), jsonEncode(m));
      case 'off':
        await off();
    }
  }

  Future<void> _on(String id, String nick, String ch, bool adv, [String gr = '']) async {
    if (id.isEmpty) return;
    final changed = id != _id || nick != _nick || ch != _ch || gr != _gr;
    _gr = gr.length > 1 ? '' : gr; // rütbe 1-9 (tek hane)
    _id = id;
    _nick = nick;
    _ch = ch;
    if (_srv == null) {
      _srv = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      _srv!.listen(_accept, onError: (Object e) => debugPrint('net srv: $e'));
    }
    if (adv && (changed || _reg == null)) {
      await _unregister();
      try {
        _reg = await nsd.register(nsd.Service(
          name: 'hoptop-$id',
          type: _type,
          port: _srv!.port,
          txt: {'id': _b(id), 'nick': _b(nick), 'ch': _b(ch), 'gr': _b(_gr)},
        ));
      } catch (e) {
        debugPrint('net register: $e');
      }
    } else if (!adv) {
      await _unregister();
    }
    if (adv && _disc == null) {
      try {
        _disc = await nsd.startDiscovery(_type, ipLookupType: nsd.IpLookupType.v4);
        _disc!.addServiceListener(_onService);
      } catch (e) {
        debugPrint('net discovery: $e');
      }
    } else if (!adv && _disc != null) {
      await _stopDiscovery();
    }
    _adv = adv;
    await _pushPeers();
  }

  void _onService(nsd.Service s, nsd.ServiceStatus status) {
    final name = s.name ?? '';
    if (!name.startsWith('hoptop-')) return;
    final id = _txt(s, 'id', 16).isNotEmpty ? _txt(s, 'id', 16) : name.substring(7);
    if (id == _id) return;
    if (status == nsd.ServiceStatus.lost) {
      _peers.remove(id);
    } else {
      final ip = s.addresses?.where((a) => a.type == InternetAddressType.IPv4).firstOrNull;
      final host = ip?.address ?? s.host;
      if (host == null || s.port == null) return;
      _peers[id] = _Peer(id, _txt(s, 'nick', 14), _txt(s, 'ch', 16), host, s.port!, _txt(s, 'gr', 1));
    }
    _pushPeers();
  }

  Future<void> _pushPeers() => _emit({
        't': 'peers',
        'list': _adv ? _peers.values.map((p) => {'id': p.id, 'nick': p.nick, 'ch': p.ch, 'gr': int.tryParse(p.gr) ?? 0}).toList() : <Object>[],
      });

  Future<void> _send(String to, String line) async {
    if (to.isEmpty || line.length > _maxLine) return;
    final s = _socks[to] ?? await (_connecting[to] ??= _connect(to));
    if (s == null) {
      await _emit({'t': 'err', 'id': to});
      return;
    }
    try {
      s.write('$line\n');
    } catch (e) {
      _drop(s);
      await _emit({'t': 'err', 'id': to});
    }
  }

  Future<Socket?> _connect(String id) async {
    try {
      final p = _peers[id];
      if (p == null) return null;
      final s = await Socket.connect(p.host, p.port, timeout: const Duration(seconds: 3));
      s.setOption(SocketOption.tcpNoDelay, true);
      _all.add(s);
      _socks[id] = s;
      _listen(s, id);
      return s;
    } catch (e) {
      debugPrint('net connect: $e');
      return null;
    } finally {
      _connecting.remove(id);
    }
  }

  void _accept(Socket s) {
    s.setOption(SocketOption.tcpNoDelay, true);
    _all.add(s);
    _listen(s, null);
  }

  /// Satır satır JSON. Satır sınırı bayt düzeyinde: satır sonu gelmeden 4 KB'ı aşan akış soketi kapatır (bellek).
  /// Giden sokette sahip bilinir; gelende ilk geçerli satırın `from`u sahip olur ve değişemez.
  /// Bir kimliğe bağlı canlı soket varken yenisi onun yerine geçemez (yanıt yönü ele geçirilemez).
  void _listen(Socket s, String? owner) {
    final buf = BytesBuilder(copy: false);
    s.listen(
      (chunk) {
        var start = 0;
        for (var i = 0; i < chunk.length; i++) {
          if (chunk[i] != 10) continue;
          buf.add(chunk.sublist(start, i));
          start = i + 1;
          final bytes = buf.takeBytes();
          if (bytes.length > _maxLine) continue;
          owner = _line(s, bytes, owner);
        }
        if (start < chunk.length) buf.add(chunk.sublist(start));
        if (buf.length > _maxLine) _drop(s);
      },
      onError: (Object e) => _drop(s),
      onDone: () => _drop(s),
      cancelOnError: true,
    );
  }

  String? _line(Socket s, List<int> bytes, String? owner) {
    Object? m;
    try {
      m = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    } catch (_) {
      return owner;
    }
    if (m is! Map) return owner;
    final from = m['from'];
    if (from is! String || from.isEmpty || from.length > 16 || from == _id) return owner;
    if (owner == null) {
      owner = from;
      _socks.putIfAbsent(from, () => s);
    } else if (owner != from) {
      return owner; // bir soket tek oyuncuya ait
    }
    _emit({'t': 'msg', 'm': m});
    return owner;
  }

  void _drop(Socket s) {
    _all.remove(s);
    final ids = _socks.entries.where((e) => identical(e.value, s)).map((e) => e.key).toList();
    for (final id in ids) {
      _socks.remove(id);
      _emit({'t': 'gone', 'id': id});
    }
    s.destroy();
  }

  Future<void> _emit(Map<String, Object?> o) async {
    try {
      await _js('window.__net&&window.__net(${jsonEncode(o)})');
    } catch (_) {}
  }

  Future<void> _unregister() async {
    final r = _reg;
    _reg = null;
    if (r != null) {
      try {
        await nsd.unregister(r);
      } catch (_) {}
    }
  }

  Future<void> _stopDiscovery() async {
    final d = _disc;
    _disc = null;
    _peers.clear();
    if (d != null) {
      try {
        await nsd.stopDiscovery(d);
      } catch (_) {}
    }
  }

  /// Uygulama arka plana geçince / kapanırken: görünmez ol, bağlantıları kapat.
  Future<void> off() async {
    await _unregister();
    await _stopDiscovery();
    for (final s in _all.toList()) {
      s.destroy();
    }
    _all.clear();
    _socks.clear();
    await _srv?.close();
    _srv = null;
    _adv = false;
  }

  static Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));
  static String _str(Object? v, int max) {
    final s = v is String ? v : '';
    return s.length > max ? s.substring(0, max) : s;
  }

  static String _txt(nsd.Service s, String k, int max) {
    final v = s.txt?[k];
    if (v == null) return '';
    try {
      return _str(utf8.decode(v, allowMalformed: true), max);
    } catch (_) {
      return '';
    }
  }
}

class _Peer {
  _Peer(this.id, this.nick, this.ch, this.host, this.port, [this.gr = '']);
  final String id, nick, ch, host, gr;
  final int port;
}
