import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_adb/adb_connection.dart';
import 'package:flutter_adb/adb_crypto.dart';
import 'package:flutter_adb/adb_pairing.dart';
import 'package:flutter_adb/adb_stream.dart';
import 'package:multicast_dns/multicast_dns.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const BabaTvRemoteApp());
}

class BabaTvRemoteApp extends StatefulWidget {
  const BabaTvRemoteApp({super.key});

  @override
  State<BabaTvRemoteApp> createState() => _BabaTvRemoteAppState();
}

class _BabaTvRemoteAppState extends State<BabaTvRemoteApp> {
  static const _kLangCode = 'tv_app_lang';
  String _langCode = 'ar';

  @override
  void initState() {
    super.initState();
    _loadLanguage();
  }

  Future<void> _loadLanguage() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_kLangCode);
    if (saved != null && mounted) {
      setState(() => _langCode = saved);
    }
  }

  Future<void> _setLanguage(String code) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLangCode, code);
    if (mounted) {
      setState(() => _langCode = code);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isRtl = _langCode == 'ar';
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'TV Remote',
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF0E1117),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2563EB),
          brightness: Brightness.dark,
        ),
      ),
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        return Directionality(
          textDirection: isRtl ? TextDirection.rtl : TextDirection.ltr,
          child: MediaQuery(
            data: mq.copyWith(
              textScaler: mq.textScaler.clamp(
                minScaleFactor: 0.85,
                maxScaleFactor: 1.12,
              ),
            ),
            child: child!,
          ),
        );
      },
      home: RemoteHomeScreen(
        langCode: _langCode,
        onLanguageChanged: _setLanguage,
      ),
    );
  }
}

class DiscoveredTv {
  final String name;
  final String ip;
  final int port;
  const DiscoveredTv({required this.name, required this.ip, required this.port});
}

class RemoteHomeScreen extends StatefulWidget {
  final String langCode;
  final ValueChanged<String> onLanguageChanged;

  const RemoteHomeScreen({
    super.key,
    required this.langCode,
    required this.onLanguageChanged,
  });

  @override
  State<RemoteHomeScreen> createState() => _RemoteHomeScreenState();
}

class _RemoteHomeScreenState extends State<RemoteHomeScreen>
    with WidgetsBindingObserver {
  static const _kSavedIp = 'tv_saved_ip';
  static const _kSavedPort = 'tv_saved_port';
  static const _kRsaKeyJson = 'tv_rsa_keypair_v1';
  static const _kAutoKeyboard = 'tv_auto_keyboard';

  final TextEditingController _textController = TextEditingController();
  final FocusNode _textFocusNode = FocusNode();

  AdbCrypto? _crypto;
  AdbConnection? _connection;
  AdbStream? _shell;
  StreamSubscription? _shellSub;
  StreamSubscription<bool>? _connSub;
  Timer? _repeatTimer;

  String _savedIp = '';
  int _savedPort = 5555;
  String _keyBadge = '';
  bool _autoKeyboard = true;

  bool _isReady = false;
  bool _isConnected = false;
  bool _isConnecting = false;
  bool _showKeyboard = false;
  String _statusKey = 'status_tap_connect';

  static const Map<String, Map<String, String>> _strings = {
    'ar': {
      'app_title': 'ريموت التلفاز',
      'connected': 'متصل',
      'disconnected': 'غير متصل',
      'connect_btn': 'اتصال بالتلفاز',
      'connecting_btn': 'جاري الاتصال...',
      'status_tap_connect': 'اضغط على الزر الأخضر للاتصال بالتلفاز',
      'status_connecting': 'جاري الاتصال... وافق على رسالة التلفاز إن ظهرت',
      'status_searching': 'جاري البحث التلقائي عن التلفاز في الشبكة...',
      'status_connected': 'متصل بالتلفاز بنجاح',
      'status_disconnected': 'انقطع الاتصال بالتلفاز',
      'status_failed': 'تعذر الاتصال. تأكد أن التلفاز يعمل وعلى نفس Wi-Fi',
      'status_need_connect': 'اضغط على "اتصال بالتلفاز" أولاً',
      'kb_title': 'الكتابة والبحث على التلفاز',
      'kb_hint': 'اكتب ما تريد البحث عنه...',
      'kb_yt': 'بحث يوتيوب',
      'kb_send': 'إرسال النص',
      'kb_sent_ar': 'تم إرسال البحث العربي مباشرة إلى يوتيوب',
      'kb_send_err': 'تعذر إرسال النص إلى التلفاز',
      'power': 'الطاقة',
      'home': 'الرئيسية',
      'mute': 'كتم',
      'youtube': 'يوتيوب',
      'netflix': 'نتفليكس',
      'voice': 'صوتي',
      'keyboard': 'كيبورد',
      'ok': 'موافق',
      'volume': 'الصوت',
      'channel': 'القناة',
      'back': 'رجوع',
      'search': 'بحث',
      'play': 'تشغيل',
      'settings': 'الإعدادات',
      'language': 'اللغة',
      'settings_title': 'إعدادات الاتصال واللغة',
      'ip_label': 'عنوان IP التلفاز',
      'port_label': 'المنفذ',
      'save_connect': 'حفظ والاتصال الآن',
      'mdns_scan': 'بحث تلقائي',
      'scanning': 'جاري البحث...',
      'pin_pair': 'اقتران PIN',
      'found_devices': 'الأجهزة المكتشفة على الشبكة:',
      'select': 'اختيار',
      'auto_kb_title': 'إظهار الكيبورد تلقائياً عند البحث',
      'auto_kb_sub': 'ويختفي تلقائياً عند الرجوع أو الرئيسية',
      'disconnect': 'قطع الاتصال الحالي',
      'key_saved': 'مفتاح الثقة محفوظ',
      'pair_title': 'اقتران لاسلكي برمز PIN',
      'pair_desc': 'من التلفاز: التصحيح اللاسلكي ← إقران الجهاز برمز الإقران',
      'pair_port': 'منفذ الإقران (5 أرقام)',
      'pair_code': 'رمز الإقران (6 أرقام)',
      'cancel': 'إلغاء',
      'pair_btn': 'اقتران',
      'pair_ok': 'تم الاقتران بنجاح! اضغط اتصال بالتلفاز',
      'pair_fail': 'فشل الاقتران: تأكد من المنفذ والرمز',
      'fill_fields': 'يرجى ملء جميع الحقول بشكل صحيح',
      'opening_app': 'جاري فتح التطبيق على التلفاز...',
    },
    'fr': {
      'app_title': 'Télécommande TV',
      'connected': 'Connecté',
      'disconnected': 'Déconnecté',
      'connect_btn': 'Connecter à la TV',
      'connecting_btn': 'Connexion...',
      'status_tap_connect': 'Appuyez sur le bouton vert pour connecter',
      'status_connecting': 'Connexion... Acceptez sur l’écran TV si demandé',
      'status_searching': 'Recherche automatique de la TV sur le Wi-Fi...',
      'status_connected': 'Connecté à la TV',
      'status_disconnected': 'Déconnecté de la TV',
      'status_failed': 'Échec. Vérifiez que la TV est sur le même Wi-Fi',
      'status_need_connect': 'Appuyez d’abord sur "Connecter à la TV"',
      'kb_title': 'Clavier et recherche TV',
      'kb_hint': 'Tapez votre recherche...',
      'kb_yt': 'YouTube',
      'kb_send': 'Envoyer',
      'kb_sent_ar': 'Recherche arabe envoyée directement sur YouTube',
      'kb_send_err': 'Impossible d’envoyer le texte',
      'power': 'Marche',
      'home': 'Accueil',
      'mute': 'Muet',
      'youtube': 'YouTube',
      'netflix': 'Netflix',
      'voice': 'Vocal',
      'keyboard': 'Clavier',
      'ok': 'OK',
      'volume': 'Volume',
      'channel': 'Chaîne',
      'back': 'Retour',
      'search': 'Chercher',
      'play': 'Lecture',
      'settings': 'Paramètres',
      'language': 'Langue',
      'settings_title': 'Connexion et langue',
      'ip_label': 'Adresse IP de la TV',
      'port_label': 'Port',
      'save_connect': 'Enregistrer et connecter',
      'mdns_scan': 'Scan auto',
      'scanning': 'Recherche...',
      'pin_pair': 'Code PIN',
      'found_devices': 'Appareils détectés :',
      'select': 'Choisir',
      'auto_kb_title': 'Clavier auto lors de la recherche',
      'auto_kb_sub': 'Se ferme automatiquement sur Retour / Accueil',
      'disconnect': 'Déconnecter',
      'key_saved': 'Clé de confiance enregistrée',
      'pair_title': 'Appairage sans fil (PIN)',
      'pair_desc': 'Sur la TV : Débogage sans fil > Associer avec un code',
      'pair_port': 'Port d’appairage (5 chiffres)',
      'pair_code': 'Code d’appairage (6 chiffres)',
      'cancel': 'Annuler',
      'pair_btn': 'Associer',
      'pair_ok': 'Appairage réussi ! Connectez-vous maintenant',
      'pair_fail': 'Échec : vérifiez le port et le code',
      'fill_fields': 'Veuillez remplir tous les champs',
      'opening_app': 'Ouverture de l’application sur la TV...',
    },
    'en': {
      'app_title': 'TV Remote',
      'connected': 'Connected',
      'disconnected': 'Offline',
      'connect_btn': 'Connect to TV',
      'connecting_btn': 'Connecting...',
      'status_tap_connect': 'Tap the green button to connect to TV',
      'status_connecting': 'Connecting... Allow prompt on TV if shown',
      'status_searching': 'Searching for TV on Wi-Fi...',
      'status_connected': 'Connected to TV',
      'status_disconnected': 'Disconnected from TV',
      'status_failed': 'Connection failed. Check TV power & same Wi-Fi',
      'status_need_connect': 'Tap "Connect to TV" first',
      'kb_title': 'Type & Search on TV',
      'kb_hint': 'Type what you want to search...',
      'kb_yt': 'YouTube',
      'kb_send': 'Send Text',
      'kb_sent_ar': 'Arabic search sent directly to YouTube',
      'kb_send_err': 'Failed to send text to TV',
      'power': 'Power',
      'home': 'Home',
      'mute': 'Mute',
      'youtube': 'YouTube',
      'netflix': 'Netflix',
      'voice': 'Voice',
      'keyboard': 'Keyboard',
      'ok': 'OK',
      'volume': 'Volume',
      'channel': 'Channel',
      'back': 'Back',
      'search': 'Search',
      'play': 'Play',
      'settings': 'Settings',
      'language': 'Language',
      'settings_title': 'Connection & Language',
      'ip_label': 'TV IP Address',
      'port_label': 'Port',
      'save_connect': 'Save & Connect',
      'mdns_scan': 'Auto Scan',
      'scanning': 'Scanning...',
      'pin_pair': 'PIN Pair',
      'found_devices': 'Detected devices:',
      'select': 'Select',
      'auto_kb_title': 'Auto-show keyboard on Search',
      'auto_kb_sub': 'Hides automatically on Back / Home',
      'disconnect': 'Disconnect',
      'key_saved': 'Trusted key saved',
      'pair_title': 'Wireless Pairing (PIN)',
      'pair_desc': 'On TV: Wireless debugging > Pair device with code',
      'pair_port': 'Pairing Port (5 digits)',
      'pair_code': 'Pairing Code (6 digits)',
      'cancel': 'Cancel',
      'pair_btn': 'Pair',
      'pair_ok': 'Paired! Tap Connect to TV now',
      'pair_fail': 'Pairing failed: check port and code',
      'fill_fields': 'Please fill in all fields',
      'opening_app': 'Opening app on TV...',
    },
  };

  String _t(String key) =>
      _strings[widget.langCode]?[key] ?? _strings['ar']![key] ?? key;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initApp();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // إعادة الاتصال تلقائياً عند العودة للتطبيق دون إزعاج
    if (state == AppLifecycleState.resumed &&
        _isReady &&
        !_isConnected &&
        !_isConnecting &&
        _savedIp.isNotEmpty) {
      _smartConnect(silent: true);
    }
  }

  Future<void> _initApp() async {
    final prefs = await SharedPreferences.getInstance();
    _savedIp = prefs.getString(_kSavedIp) ?? '';
    _savedPort = prefs.getInt(_kSavedPort) ?? 5555;
    _autoKeyboard = prefs.getBool(_kAutoKeyboard) ?? true;
    _crypto = await _loadOrCreateCrypto(prefs);

    if (mounted) {
      setState(() => _isReady = true);
      // اتصال تلقائي فوري عند فتح التطبيق إذا كان IP التلفاز محفوظاً
      if (_savedIp.isNotEmpty) {
        _smartConnect(silent: true);
      }
    }
  }

  Future<AdbCrypto> _loadOrCreateCrypto(SharedPreferences prefs) async {
    final rawJson = prefs.getString(_kRsaKeyJson);
    if (rawJson != null && rawJson.isNotEmpty) {
      final map = jsonDecode(rawJson) as Map<String, dynamic>;
      final n = BigInt.parse(map['n'] as String);
      final pub = pc.RSAPublicKey(n, BigInt.parse(map['e'] as String));
      final priv = pc.RSAPrivateKey(
        n,
        BigInt.parse(map['d'] as String),
        BigInt.parse(map['p'] as String),
        BigInt.parse(map['q'] as String),
      );
      _keyBadge = n.toRadixString(16).substring(0, 6).toUpperCase();
      return AdbCrypto(
        keyPair: pc.AsymmetricKeyPair<pc.RSAPublicKey, pc.RSAPrivateKey>(
          pub,
          priv,
        ),
        adbKeyName: 'baba-tv-remote@flutter',
      );
    }

    final generated = AdbCrypto.generateAdbKeyPair();
    final pub = generated.publicKey;
    final priv = generated.privateKey;
    final n = pub.modulus!;
    _keyBadge = n.toRadixString(16).substring(0, 6).toUpperCase();

    await prefs.setString(
      _kRsaKeyJson,
      jsonEncode({
        'n': n.toString(),
        'e': pub.exponent!.toString(),
        'd': priv.privateExponent!.toString(),
        'p': priv.p!.toString(),
        'q': priv.q!.toString(),
      }),
    );

    return AdbCrypto(
      keyPair: generated,
      adbKeyName: 'baba-tv-remote@flutter',
    );
  }

  // فحص سريع جداً (ثانيتان) للتأكد أن التلفاز يستجيب على المنفذ قبل بدء مصافحة ADB
  Future<bool> _isPortOpen(String ip, int port) async {
    try {
      final socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(seconds: 2),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _smartConnect({bool silent = false}) async {
    if (!_isReady || _crypto == null || _isConnecting) return;

    if (!silent) HapticFeedback.mediumImpact();
    setState(() {
      _isConnecting = true;
      _statusKey = 'status_connecting';
    });

    await _disconnect(updateUi: false);

    // 1. تجربة العنوان المحفوظ أولاً مع مهلة كافية (25 ثانية) لقبول نافذة التلفاز
    if (_savedIp.isNotEmpty) {
      if (await _isPortOpen(_savedIp, _savedPort)) {
        final ok = await _tryConnect(_savedIp, _savedPort);
        if (ok) return;
      }
    }

    // 2. إذا لم يستجب العنوان المحفوظ نبحث تلقائياً عبر mDNS
    if (mounted) {
      setState(() => _statusKey = 'status_searching');
    }

    final found = await _discoverTvsViaMdns();
    for (final tv in found) {
      if (await _isPortOpen(tv.ip, tv.port)) {
        final ok = await _tryConnect(tv.ip, tv.port);
        if (ok) {
          await _saveEndpoint(tv.ip, tv.port);
          return;
        }
      }
    }

    if (mounted) {
      setState(() {
        _isConnected = false;
        _isConnecting = false;
        _statusKey = 'status_failed';
      });
    }
  }

  Future<bool> _tryConnect(String ip, int port) async {
    AdbConnection? conn;
    try {
      conn = AdbConnection(ip, port, _crypto!);
      // مهلة 25 ثانية تمنح وقتاً مريحاً لتفعيل "السماح دائماً" والضغط على "سماح"
      final connected =
          await conn.connect().timeout(const Duration(seconds: 25));
      if (!connected) {
        await conn.disconnect();
        return false;
      }

      final shell = await conn.openShell().timeout(const Duration(seconds: 6));

      // تفريغ مخرجات القناة باستمرار يمنع امتلاء المخزن المؤقت وتباطؤ الأزرار
      _shellSub = shell.onPayload.listen((_) {});

      _connSub = conn.onConnectionChanged.listen((active) {
        if (!active && mounted) {
          setState(() {
            _isConnected = false;
            _showKeyboard = false;
            _statusKey = 'status_disconnected';
          });
        }
      });

      if (mounted) {
        setState(() {
          _connection = conn;
          _shell = shell;
          _isConnected = true;
          _isConnecting = false;
          _statusKey = 'status_connected';
        });
      }
      return true;
    } catch (_) {
      try {
        await conn?.disconnect();
      } catch (_) {}
      return false;
    }
  }

  Future<void> _saveEndpoint(String ip, int port) async {
    _savedIp = ip;
    _savedPort = port;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSavedIp, ip);
    await prefs.setInt(_kSavedPort, port);
  }

  Future<List<DiscoveredTv>> _discoverTvsViaMdns() async {
    final results = <DiscoveredTv>[];
    final seen = <String>{};

    final client = MDnsClient(
      rawDatagramSocketFactory: (host, int port,
          {bool? reuseAddress, bool? reusePort, int? ttl}) {
        return RawDatagramSocket.bind(
          host,
          port,
          reuseAddress: true,
          reusePort: false,
          ttl: ttl ?? 1,
        );
      },
    );

    try {
      await client.start();
      const serviceTypes = [
        '_adb-tls-connect._tcp.local',
        '_adb._tcp.local',
        '_androidtvremote2._tcp.local',
      ];

      for (final service in serviceTypes) {
        try {
          await for (final ptr in client
              .lookup<PtrResourceRecord>(
                ResourceRecordQuery.serverPointer(service),
              )
              .timeout(const Duration(milliseconds: 1500))) {
            await for (final srv in client
                .lookup<SrvResourceRecord>(
                  ResourceRecordQuery.service(ptr.domainName),
                )
                .timeout(const Duration(milliseconds: 800))) {
              await for (final ipRec in client
                  .lookup<IPAddressResourceRecord>(
                    ResourceRecordQuery.addressIPv4(srv.target),
                  )
                  .timeout(const Duration(milliseconds: 800))) {
                final ip = ipRec.address.address;
                final port = service == '_androidtvremote2._tcp.local'
                    ? 5555
                    : srv.port;
                if (seen.add('$ip:$port')) {
                  results.add(DiscoveredTv(
                    name: ptr.domainName.split('.').first,
                    ip: ip,
                    port: port,
                  ));
                }
              }
            }
          }
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      client.stop();
    }

    return results;
  }

  // إرسال سريع للأوامر: أوامر الأسهم والصوت تعمل بتوازٍ فوري، وOK/رجوع تنتظر انتهاء الحركة السابقة
  Future<void> _sendKey(
    int keyCode, {
    bool fastParallel = false,
    bool? toggleKeyboard,
  }) async {
    HapticFeedback.lightImpact();

    if (!_isConnected || _shell == null) {
      _showNotice(_t('status_need_connect'));
      return;
    }

    if (toggleKeyboard != null && _autoKeyboard) {
      setState(() => _showKeyboard = toggleKeyboard);
      if (!toggleKeyboard) _textFocusNode.unfocus();
    }

    final cmd = fastParallel
        ? 'input keyevent $keyCode >/dev/null 2>&1 &\n'
        : 'wait; input keyevent $keyCode >/dev/null 2>&1 &\n';

    try {
      await _shell!.writeString(cmd);
    } catch (_) {
      setState(() {
        _isConnected = false;
        _statusKey = 'status_disconnected';
      });
    }
  }

  void _startRepeat(int keyCode) {
    _stopRepeat();
    _sendKey(keyCode, fastParallel: true);
    _repeatTimer = Timer.periodic(
      const Duration(milliseconds: 220),
      (_) => _sendKey(keyCode, fastParallel: true),
    );
  }

  void _stopRepeat() {
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  Future<void> _launchApp(String packageName) async {
    HapticFeedback.mediumImpact();
    if (!_isConnected || _shell == null) {
      _showNotice(_t('status_need_connect'));
      return;
    }

    setState(() => _showKeyboard = false);
    _textFocusNode.unfocus();

    try {
      await _shell!.writeString(
        '(monkey -p $packageName -c android.intent.category.LEANBACK_LAUNCHER 1 || monkey -p $packageName 1) >/dev/null 2>&1 &\n',
      );
      _showNotice(_t('opening_app'));
    } catch (_) {}
  }

  Future<void> _sendText({bool searchYoutube = false}) async {
    final raw = _textController.text.trim();
    if (raw.isEmpty) return;

    HapticFeedback.lightImpact();
    if (!_isConnected || _shell == null) {
      _showNotice(_t('status_need_connect'));
      return;
    }

    final hasArabic = RegExp(r'[\u0600-\u06FF]').hasMatch(raw);

    try {
      if (searchYoutube || hasArabic) {
        final encoded = Uri.encodeQueryComponent(raw);
        await _shell!.writeString(
          'am start -a android.intent.action.VIEW -d "https://www.youtube.com/results?search_query=$encoded" >/dev/null 2>&1 &\n',
        );
        if (hasArabic && !searchYoutube) {
          _showNotice(_t('kb_sent_ar'));
        }
      } else {
        final escaped = raw
            .replaceAll(r'\', r'\\')
            .replaceAll('"', r'\"')
            .replaceAll("'", r"\'")
            .replaceAll('&', r'\&')
            .replaceAll(';', r'\;')
            .replaceAll('(', r'\(')
            .replaceAll(')', r'\)')
            .replaceAll(' ', '%s');
        await _shell!.writeString(
          '(input text "$escaped" && input keyevent 66) >/dev/null 2>&1 &\n',
        );
      }

      _textController.clear();
      _textFocusNode.unfocus();
      if (_autoKeyboard && mounted) {
        setState(() => _showKeyboard = false);
      }
    } catch (_) {
      _showNotice(_t('kb_send_err'));
    }
  }

  Future<void> _disconnect({bool updateUi = true}) async {
    _stopRepeat();
    await _shellSub?.cancel();
    await _connSub?.cancel();
    _shellSub = null;
    _connSub = null;
    try {
      await _shell?.sendClose();
      await _connection?.disconnect();
    } catch (_) {}
    _shell = null;
    _connection = null;
    if (updateUi && mounted) {
      setState(() {
        _isConnected = false;
        _isConnecting = false;
        _showKeyboard = false;
        _statusKey = 'status_disconnected';
      });
    }
  }

  void _showNotice(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg, textAlign: TextAlign.center),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  Future<void> _showLanguagePicker() async {
    await showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF161B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _t('language'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 14),
            _langOption(ctx, 'ar', 'العربية'),
            _langOption(ctx, 'fr', 'Français'),
            _langOption(ctx, 'en', 'English'),
          ],
        ),
      ),
    );
  }

  Widget _langOption(BuildContext ctx, String code, String label) {
    final selected = widget.langCode == code;
    return Card(
      color: selected ? const Color(0xFF1D4ED8) : const Color(0xFF1F2937),
      child: ListTile(
        title: Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        trailing: selected ? const Icon(Icons.check_circle) : null,
        onTap: () {
          widget.onLanguageChanged(code);
          Navigator.pop(ctx);
        },
      ),
    );
  }

  Future<void> _openSettingsSheet() async {
    final ipCtrl = TextEditingController(
      text: _savedIp.isEmpty ? '192.168.1.100' : _savedIp,
    );
    final portCtrl = TextEditingController(text: _savedPort.toString());
    List<DiscoveredTv> discovered = [];
    bool scanning = false;

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF161B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: EdgeInsets.only(
            left: 20,
            right: 20,
            top: 20,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _t('settings_title'),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 14),
                // اختيار اللغة السريع
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'ar', label: Text('العربية')),
                    ButtonSegment(value: 'fr', label: Text('Français')),
                    ButtonSegment(value: 'en', label: Text('English')),
                  ],
                  selected: {widget.langCode},
                  onSelectionChanged: (s) {
                    widget.onLanguageChanged(s.first);
                    setSheetState(() {});
                  },
                ),
                const SizedBox(height: 16),
                // حقول IP والمنفذ دائماً LTR لعدم عكس الأرقام
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: TextField(
                          controller: ipCtrl,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: _t('ip_label'),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: portCtrl,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: _t('port_label'),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: () async {
                    final ip = ipCtrl.text.trim();
                    final port = int.tryParse(portCtrl.text.trim()) ?? 5555;
                    if (ip.isEmpty) return;
                    await _saveEndpoint(ip, port);
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _smartConnect();
                  },
                  icon: const Icon(Icons.save),
                  label: Text(_t('save_connect')),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: scanning
                            ? null
                            : () async {
                                setSheetState(() => scanning = true);
                                final list = await _discoverTvsViaMdns();
                                setSheetState(() {
                                  discovered = list;
                                  scanning = false;
                                });
                              },
                        icon: const Icon(Icons.radar),
                        label: Text(scanning ? _t('scanning') : _t('mdns_scan')),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () {
                          final ip = ipCtrl.text.trim();
                          Navigator.pop(ctx);
                          _showWirelessPairingDialog(ip);
                        },
                        icon: const Icon(Icons.phonelink_setup),
                        label: Text(_t('pin_pair')),
                      ),
                    ),
                  ],
                ),
                if (discovered.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    _t('found_devices'),
                    style: const TextStyle(color: Colors.grey),
                  ),
                  const SizedBox(height: 6),
                  ...discovered.map(
                    (tv) => Card(
                      color: const Color(0xFF1F2937),
                      child: ListTile(
                        leading: const Icon(Icons.tv, color: Colors.greenAccent),
                        title: Text(tv.name),
                        subtitle: Text('${tv.ip}:${tv.port}'),
                        trailing: Text(_t('select')),
                        onTap: () {
                          ipCtrl.text = tv.ip;
                          portCtrl.text = tv.port.toString();
                        },
                      ),
                    ),
                  ),
                ],
                const Divider(height: 26),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_t('auto_kb_title')),
                  subtitle: Text(_t('auto_kb_sub')),
                  value: _autoKeyboard,
                  onChanged: (val) async {
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.setBool(_kAutoKeyboard, val);
                    setState(() => _autoKeyboard = val);
                    setSheetState(() {});
                  },
                ),
                if (_keyBadge.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '${_t('key_saved')}: #$_keyBadge',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ),
                if (_isConnected) ...[
                  const SizedBox(height: 8),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.redAccent,
                    ),
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await _disconnect();
                    },
                    icon: const Icon(Icons.link_off),
                    label: Text(_t('disconnect')),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    ipCtrl.dispose();
    portCtrl.dispose();
  }

  Future<void> _showWirelessPairingDialog(String defaultIp) async {
    final ipCtrl = TextEditingController(
      text: defaultIp.isEmpty ? _savedIp : defaultIp,
    );
    final portCtrl = TextEditingController();
    final codeCtrl = TextEditingController();

    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('pair_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _t('pair_desc'),
              style: const TextStyle(fontSize: 13, color: Colors.grey),
            ),
            const SizedBox(height: 12),
            Directionality(
              textDirection: TextDirection.ltr,
              child: Column(
                children: [
                  TextField(
                    controller: ipCtrl,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: _t('ip_label'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: portCtrl,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: _t('pair_port'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: codeCtrl,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: _t('pair_code'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(_t('cancel')),
          ),
          FilledButton(
            onPressed: () async {
              final ip = ipCtrl.text.trim();
              final pairPort = int.tryParse(portCtrl.text.trim()) ?? 0;
              final code = codeCtrl.text.trim();
              Navigator.pop(ctx);

              if (ip.isEmpty || pairPort == 0 || code.isEmpty || _crypto == null) {
                _showNotice(_t('fill_fields'));
                return;
              }

              try {
                final ok = await AdbPairing.pair(ip, pairPort, code, _crypto!);
                if (ok) {
                  await _saveEndpoint(ip, _savedPort);
                  _showNotice(_t('pair_ok'));
                } else {
                  _showNotice(_t('pair_fail'));
                }
              } catch (_) {
                _showNotice(_t('pair_fail'));
              }
            },
            child: Text(_t('pair_btn')),
          ),
        ],
      ),
    );

    ipCtrl.dispose();
    portCtrl.dispose();
    codeCtrl.dispose();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disconnect(updateUi: false);
    _textController.dispose();
    _textFocusNode.dispose();
    super.dispose();
  }

  Widget _labeledCircleButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color backgroundColor = const Color(0xFF1F2937),
    double size = 60,
  }) {
    return SizedBox(
      width: size + 18,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: size,
            height: size,
            child: ElevatedButton(
              onPressed: onTap,
              style: ElevatedButton.styleFrom(
                shape: const CircleBorder(),
                padding: EdgeInsets.zero,
                backgroundColor: backgroundColor,
                elevation: 3,
              ),
              child: Icon(icon, size: 28, color: Colors.white),
            ),
          ),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13,
                height: 1.2,
                fontWeight: FontWeight.w600,
                color: Color(0xFFD1D5DB),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _shortcutChip({
    required String label,
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: ElevatedButton(
        onPressed: onTap,
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 22),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.2,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _dpadBtn(IconData icon, int keyCode) {
    return GestureDetector(
      onLongPressStart: (_) => _startRepeat(keyCode),
      onLongPressEnd: (_) => _stopRepeat(),
      child: SizedBox(
        width: 66,
        height: 66,
        child: ElevatedButton(
          onPressed: () => _sendKey(keyCode, fastParallel: true),
          style: ElevatedButton.styleFrom(
            shape: const CircleBorder(),
            padding: EdgeInsets.zero,
            backgroundColor: const Color(0xFF27303F),
            foregroundColor: Colors.white,
          ),
          child: Icon(icon, size: 34),
        ),
      ),
    );
  }

  Widget _repeatableIconBtn(IconData icon, int keyCode) {
    return GestureDetector(
      onLongPressStart: (_) => _startRepeat(keyCode),
      onLongPressEnd: (_) => _stopRepeat(),
      child: IconButton(
        iconSize: 32,
        icon: Icon(icon),
        onPressed: () => _sendKey(keyCode, fastParallel: true),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF161B22),
        elevation: 0,
        title: Row(
          children: [
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _t('app_title'),
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: _isConnected
                    ? const Color(0xFF064E3B)
                    : const Color(0xFF374151),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.circle,
                    size: 8,
                    color: _isConnected
                        ? Colors.greenAccent
                        : Colors.orangeAccent,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    _isConnected ? _t('connected') : _t('disconnected'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _t('language'),
            icon: const Icon(Icons.language),
            onPressed: _showLanguagePicker,
          ),
          IconButton(
            tooltip: _t('settings'),
            icon: const Icon(Icons.settings),
            onPressed: _openSettingsSheet,
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(
            children: [
              // 1. زر الاتصال الأخضر (يختفي بعد الاتصال)
              AnimatedSize(
                duration: const Duration(milliseconds: 250),
                child: _isConnected
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          children: [
                            SizedBox(
                              width: double.infinity,
                              height: 56,
                              child: ElevatedButton.icon(
                                onPressed:
                                    _isConnecting ? null : () => _smartConnect(),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF16A34A),
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(18),
                                  ),
                                ),
                                icon: _isConnecting
                                    ? const SizedBox(
                                        width: 22,
                                        height: 22,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2.5,
                                          color: Colors.white,
                                        ),
                                      )
                                    : const Icon(Icons.wifi, size: 26),
                                label: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    _isConnecting
                                        ? _t('connecting_btn')
                                        : _t('connect_btn'),
                                    style: const TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _t(_statusKey),
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 13,
                                color: Colors.orangeAccent,
                              ),
                            ),
                          ],
                        ),
                      ),
              ),

              // 2. لوحة المفاتيح الذكية
              AnimatedSize(
                duration: const Duration(milliseconds: 220),
                child: !_showKeyboard
                    ? const SizedBox.shrink()
                    : Container(
                        margin: const EdgeInsets.only(bottom: 16),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFF161B22),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: const Color(0xFF2563EB),
                            width: 1.5,
                          ),
                        ),
                        child: Column(
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Row(
                                    children: [
                                      const Icon(
                                        Icons.keyboard,
                                        color: Colors.lightBlueAccent,
                                        size: 20,
                                      ),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          _t('kb_title'),
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 14,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.close, size: 20),
                                  onPressed: () {
                                    _textFocusNode.unfocus();
                                    setState(() => _showKeyboard = false);
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            TextField(
                              controller: _textController,
                              focusNode: _textFocusNode,
                              textInputAction: TextInputAction.search,
                              onSubmitted: (_) => _sendText(),
                              decoration: InputDecoration(
                                hintText: _t('kb_hint'),
                                filled: true,
                                fillColor: const Color(0xFF0E1117),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: FilledButton.icon(
                                    onPressed: () =>
                                        _sendText(searchYoutube: true),
                                    style: FilledButton.styleFrom(
                                      backgroundColor: const Color(0xFFDC2626),
                                    ),
                                    icon: const Icon(Icons.play_circle_fill),
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(_t('kb_yt')),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: FilledButton.icon(
                                    onPressed: () => _sendText(),
                                    icon: const Icon(Icons.send),
                                    label: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(_t('kb_send')),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
              ),

              // 3. الصف العلوي السريع
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _labeledCircleButton(
                    icon: Icons.power_settings_new,
                    label: _t('power'),
                    backgroundColor: const Color(0xFFDC2626),
                    onTap: () => _sendKey(26, toggleKeyboard: false),
                  ),
                  _labeledCircleButton(
                    icon: Icons.home,
                    label: _t('home'),
                    onTap: () => _sendKey(3, toggleKeyboard: false),
                  ),
                  _labeledCircleButton(
                    icon: Icons.volume_off,
                    label: _t('mute'),
                    onTap: () => _sendKey(164),
                  ),
                ],
              ),
              const SizedBox(height: 18),

              // 4. اختصارات سريعة
              Row(
                children: [
                  _shortcutChip(
                    label: _t('youtube'),
                    icon: Icons.play_circle_outline,
                    color: const Color(0xFFB91C1C),
                    onTap: () => _launchApp('com.google.android.youtube.tv'),
                  ),
                  const SizedBox(width: 8),
                  _shortcutChip(
                    label: _t('netflix'),
                    icon: Icons.movie_outlined,
                    color: const Color(0xFF7F1D1D),
                    onTap: () => _launchApp('com.netflix.ninja'),
                  ),
                  const SizedBox(width: 8),
                  _shortcutChip(
                    label: _t('voice'),
                    icon: Icons.mic,
                    color: const Color(0xFF6D28D9),
                    onTap: () => _sendKey(219),
                  ),
                  const SizedBox(width: 8),
                  _shortcutChip(
                    label: _t('keyboard'),
                    icon: Icons.keyboard,
                    color: const Color(0xFF1D4ED8),
                    onTap: () {
                      HapticFeedback.lightImpact();
                      setState(() => _showKeyboard = !_showKeyboard);
                      if (_showKeyboard) {
                        Future.delayed(
                          const Duration(milliseconds: 150),
                          () => _textFocusNode.requestFocus(),
                        );
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 22),

              // 5. لوحة الاتجاهات (اتجاه ثابت LTR ليبقى اليسار يساراً واليمين يميناً في كل اللغات)
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFF161B22),
                  borderRadius: BorderRadius.circular(36),
                ),
                child: Column(
                  children: [
                    _dpadBtn(Icons.keyboard_arrow_up, 19),
                    const SizedBox(height: 10),
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _dpadBtn(Icons.keyboard_arrow_left, 21),
                          const SizedBox(width: 14),
                          SizedBox(
                            width: 84,
                            height: 84,
                            child: ElevatedButton(
                              onPressed: () => _sendKey(23),
                              style: ElevatedButton.styleFrom(
                                shape: const CircleBorder(),
                                padding: const EdgeInsets.all(8),
                                backgroundColor: const Color(0xFF2563EB),
                                foregroundColor: Colors.white,
                                elevation: 4,
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  _t('ok'),
                                  maxLines: 1,
                                  style: const TextStyle(
                                    fontSize: 19,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                          _dpadBtn(Icons.keyboard_arrow_right, 22),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    _dpadBtn(Icons.keyboard_arrow_down, 20),
                  ],
                ),
              ),
              const SizedBox(height: 22),

              // 6. القسم السفلي: الصوت - الرجوع والبحث والتشغيل - القنوات
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    width: 72,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF161B22),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Column(
                      children: [
                        _repeatableIconBtn(Icons.add, 24),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              _t('volume'),
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.grey,
                              ),
                            ),
                          ),
                        ),
                        _repeatableIconBtn(Icons.remove, 25),
                      ],
                    ),
                  ),
                  Column(
                    children: [
                      _labeledCircleButton(
                        icon: Icons.arrow_back,
                        label: _t('back'),
                        backgroundColor: const Color(0xFF374151),
                        onTap: () => _sendKey(4, toggleKeyboard: false),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          _labeledCircleButton(
                            icon: Icons.search,
                            label: _t('search'),
                            size: 52,
                            onTap: () {
                              _sendKey(84, toggleKeyboard: true);
                              Future.delayed(
                                const Duration(milliseconds: 200),
                                () => _textFocusNode.requestFocus(),
                              );
                            },
                          ),
                          const SizedBox(width: 6),
                          _labeledCircleButton(
                            icon: Icons.play_arrow,
                            label: _t('play'),
                            size: 52,
                            onTap: () => _sendKey(85),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Container(
                    width: 72,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF161B22),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Column(
                      children: [
                        _repeatableIconBtn(Icons.keyboard_arrow_up, 166),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              _t('channel'),
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.grey,
                              ),
                            ),
                          ),
                        ),
                        _repeatableIconBtn(Icons.keyboard_arrow_down, 167),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
