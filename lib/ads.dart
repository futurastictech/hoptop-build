import 'dart:async';
import 'dart:io';

import 'package:app_tracking_transparency/app_tracking_transparency.dart';
import 'package:flutter/foundation.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

/// 8 Ara 2026: ödüllü reklamla "devam et" (oyunda yanınca, tur başına bir kez).
///
/// Kimlikler herkese açıktır (uygulamanın içinde gönderilir), sır değildir.
/// AdMob uygulama kimlikleri ayrıca AndroidManifest.xml ve Info.plist'te; üçü aynı tutulmalı.
///   Android uygulama: ca-app-pub-6470338276121414~8608507230
///   iOS uygulama:     ca-app-pub-6470338276121414~8117231842
const _releaseRewarded = {
  'android': 'ca-app-pub-6470338276121414/6232917499', // devam_odullu
  'ios': 'ca-app-pub-6470338276121414/5587592221', // devam_odullu
};

/// Google'ın resmî ÖRNEK birimleri: debug/profile'da hep bunlar (geliştirirken gerçek reklama
/// dokunmak AdMob hesabını riske atar). https://developers.google.com/admob/android/test-ads
const _testRewarded = {
  'android': 'ca-app-pub-3940256099942544/5224354917',
  'ios': 'ca-app-pub-3940256099942544/1712485313',
};

/// Onay (UMP) → iOS'ta ATT → SDK → ödüllü reklamı önceden yükle. Oyun yalnız reklam HAZIRKEN teklif eder.
class RewardAds {
  RewardAds(this._notify);

  /// Hazır olma durumu değişince oyuna bildirilir (true/false).
  final void Function(bool ready) _notify;

  bool get _supported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);
  String get _unit => (kReleaseMode ? _releaseRewarded : _testRewarded)[Platform.isIOS ? 'ios' : 'android']!;

  bool _started = false;
  bool _sdk = false; // MobileAds başlatıldı
  bool _canRequest = false;
  bool _loading = false;
  bool _showing = false;
  int _fails = 0;
  int _gen = 0; // gizlilik tercihi değişince artar: eski tercihle yüklenen reklam atılır
  RewardedAd? _ad;
  Timer? _retry;

  bool get ready => _ad != null && !_showing;

  /// İlk kareden sonra bir kez. Hatalar yutulur: reklamsız oyun sürer.
  Future<void> start() async {
    if (!_supported || _started) return;
    _started = true;
    try {
      _canRequest = await _consent();
      if (!_canRequest) return;
      await _att();
      await MobileAds.instance.initialize();
      _sdk = true;
      _load();
    } catch (e) {
      debugPrint('reklam başlatılamadı: $e');
      _started = false;
    }
  }

  /// Google UMP: AEA/BK/İsviçre (ve gerekirse ABD eyaletleri) için onay formu; gerekmiyorsa hemen döner.
  Future<bool> _consent() async {
    final info = ConsentInformation.instance;
    final upd = Completer<bool>();
    info.requestConsentInfoUpdate(
      ConsentRequestParameters(),
      () => upd.isCompleted ? null : upd.complete(true),
      (FormError e) {
        debugPrint('UMP güncellenemedi: ${e.message}');
        if (!upd.isCompleted) upd.complete(false);
      },
    );
    final ok = await upd.future.timeout(const Duration(seconds: 15), onTimeout: () => false);
    if (ok) {
      final shown = Completer<void>();
      ConsentForm.loadAndShowConsentFormIfRequired((FormError? e) {
        if (e != null) debugPrint('UMP formu: ${e.message}');
        if (!shown.isCompleted) shown.complete();
      });
      await shown.future.timeout(const Duration(minutes: 5), onTimeout: () {});
    }
    // Bilgi güncellenemese de önceki oturumdaki onay geçerliyse reklam istenebilir.
    return info.canRequestAds();
  }

  /// iOS: izleme izni yalnız bir kez, UMP'den sonra ve SDK'dan önce sorulur. Hayır denirse reklam yine
  /// gelir (kişiselleştirilmemiş).
  Future<void> _att() async {
    if (!Platform.isIOS) return;
    try {
      if (await AppTrackingTransparency.trackingAuthorizationStatus == TrackingStatus.notDetermined) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        await AppTrackingTransparency.requestTrackingAuthorization();
      }
    } catch (e) {
      debugPrint('ATT: $e');
    }
  }

  void _load() {
    if (!_canRequest || _loading || _ad != null) return;
    _loading = true;
    final gen = _gen;
    RewardedAd.load(
      adUnitId: _unit,
      request: const AdRequest(),
      rewardedAdLoadCallback: RewardedAdLoadCallback(
        onAdLoaded: (ad) {
          _loading = false;
          if (gen != _gen || !_canRequest) {
            // Yükleme sürerken tercih değişti (Codex P2): bu reklamı kullanma, yenisini iste.
            ad.dispose();
            _load();
            return;
          }
          _fails = 0;
          _ad = ad;
          _notify(true);
        },
        onAdFailedToLoad: (e) {
          _loading = false;
          if (gen != _gen || !_canRequest) return _load();
          _fails++;
          debugPrint('ödüllü reklam yüklenemedi (${e.code}): ${e.message}');
          // Artan bekleme: 30 sn, 1 dk, 2 dk … en çok 10 dk (doldurma yoksa sunucuyu boğma).
          final s = (30 * (1 << (_fails - 1).clamp(0, 5))).clamp(30, 600);
          _retry?.cancel();
          _retry = Timer(Duration(seconds: s), _load);
        },
      ),
    );
  }

  /// Reklamı gösterir; kullanıcı ödülü kazandıysa true. Kapanana kadar bekler.
  Future<bool> show() async {
    final ad = _ad;
    if (ad == null || _showing) {
      _load();
      return false;
    }
    _ad = null;
    _showing = true;
    _notify(false);
    var earned = false;
    var closed = false;
    final done = Completer<void>();
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdDismissedFullScreenContent: (a) {
        closed = true;
        a.dispose();
        if (!done.isCompleted) done.complete();
      },
      onAdFailedToShowFullScreenContent: (a, e) {
        debugPrint('reklam gösterilemedi: ${e.message}');
        a.dispose();
        if (!done.isCompleted) done.complete();
      },
    );
    try {
      await ad.show(onUserEarnedReward: (_, _) => earned = true);
      // Oyun yalnız reklam KAPANINCA sürer (Codex: ödülden sonra son ekranda beklenirse oyun arkada başlıyordu).
      // Kapanış geri çağrısı hiç gelmezse son çare: 10 dk sonra oyun kilitli kalmasın; ama devam ETMEZ
      // (Codex P2: reklam ekranı hâlâ açıkken oyun arkada başlıyordu). Oyun "reklam yüklenemedi"ye düşer.
      await done.future.timeout(const Duration(minutes: 10), onTimeout: () {});
    } catch (e) {
      debugPrint('reklam: $e');
    } finally {
      _showing = false;
      _load(); // bir sonrakini hemen hazırla
    }
    return earned && closed;
  }

  /// AB/BK'da kullanıcı onayını sonradan değiştirebilmeli (Ayarlar → "Reklam gizlilik tercihleri").
  Future<bool> privacyRequired() async {
    if (!_supported) return false;
    try {
      return await ConsentInformation.instance.getPrivacyOptionsRequirementStatus() ==
          PrivacyOptionsRequirementStatus.required;
    } catch (_) {
      return false;
    }
  }

  Future<void> showPrivacy() async {
    if (!_supported) return;
    final done = Completer<void>();
    try {
      await ConsentForm.showPrivacyOptionsForm((FormError? e) {
        if (e != null) debugPrint('UMP gizlilik formu: ${e.message}');
        if (!done.isCompleted) done.complete();
      });
      await done.future.timeout(const Duration(minutes: 5), onTimeout: () {});
    } catch (e) {
      debugPrint('UMP gizlilik formu açılamadı: $e');
    }
    // Tercih formu her kapanışta: önceki tercihle yüklenmiş reklam atılır (Codex P2). Onay sürüyorsa yenisi
    // güncel tercihle istenir; geri çekildiyse istenmez; ilk kez verildiyse SDK başlar.
    _gen++;
    _canRequest = false; // izin sonucu gelene kadar yeni istek açılmasın (Codex P2, 2. tur)
    _retry?.cancel();
    _ad?.dispose();
    _ad = null;
    _notify(false);
    final can = await ConsentInformation.instance.canRequestAds();
    if (!can) return;
    if (_sdk) {
      _canRequest = true;
      _fails = 0;
      _load();
    } else {
      _started = false;
      await start();
    }
  }

  void dispose() {
    _retry?.cancel();
    _ad?.dispose();
    _ad = null;
  }
}
