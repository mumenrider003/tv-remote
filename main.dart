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

class BabaTvRemoteApp extends StatelessWidget {
  const BabaTvRemoteApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'ريموت التلفاز',
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF0E1117),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2563EB),
          brightness: Brightness.dark,
        ),
      ),
      home: const RemoteHomeScreen(),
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
  const RemoteHomeScreen({super.key});

  @override
  State<RemoteHomeScreen> createState() => _RemoteHomeScreenState();
}

class _RemoteHomeScreenState extends State<RemoteHomeScreen> {
  // مفاتيح التخزين الدائم في ذاكرة الهاتف
  static const _kSavedIp = 'tv_saved_ip';
  static const _kSavedPort = 'tv_saved_port';
  static const _kRsaKeyJson = 'tv_rsa_keypair_v1';
  static const _kAutoKeyboard = 'tv_auto_keyboard';

  final TextEditingController _textController = TextEditingController();
  final FocusNode _textFocusNode = FocusNode();

  AdbCrypto? _crypto;
  AdbConnection? _connection;
  AdbStream? _shell;

  String _savedIp = '';
  int _savedPort = 5555;
  bool _autoKeyboard = true;

  bool _isReady = false;
  bool _isConnected = false;
  bool _isConnecting = false;
  bool _showKeyboard = false;
  String _statusText = 'اضغط على الزر الأخضر للاتصال بالتلفاز';

  Timer? _keyboardPollTimer;

  @override
  void initState() {
    super.initState();
    _initApp();
  }

  // تحميل الإعدادات ومفتاح الأمان المحفوظ عند فتح التطبيق
  Future<void> _initApp() async {
    final prefs = await SharedPreferences.getInstance();
    _savedIp = prefs.getString(_kSavedIp) ?? '';
    _savedPort = prefs.getInt(_kSavedPort) ?? 5555;
    _autoKeyboard = prefs.getBool(_kAutoKeyboard) ?? true;
    _crypto = await _loadOrCreateCrypto(prefs);

    if (mounted) {
      setState(() => _isReady = true);
    }
  }

  // إنشاء مفتاح RSA مرة واحدة وحفظه للأبد لتفادي تكرار طلب الموافقة على التلفاز
  Future<AdbCrypto> _loadOrCreateCrypto(SharedPreferences prefs) async {
    final rawJson = prefs.getString(_kRsaKeyJson);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        final map = jsonDecode(rawJson) as Map<String, dynamic>;
        final pub = pc.RSAPublicKey(
          BigInt.parse(map['n'] as String),
          BigInt.parse(map['e'] as String),
        );
        final priv = pc.RSAPrivateKey(
          BigInt.parse(map['n'] as String),
          BigInt.parse(map['d'] as String),
          BigInt.parse(map['p'] as String),
          BigInt.parse(map['q'] as String),
        );
        return AdbCrypto(
          keyPair: pc.AsymmetricKeyPair<pc.RSAPublicKey, pc.RSAPrivateKey>(
            pub,
            priv,
          ),
          adbKeyName: 'baba-tv-remote@flutter',
        );
      } catch (_) {
        // في حال تلف المفتاح لأي سبب نولّد مفتاحاً جديداً
      }
    }

    final generated = AdbCrypto.generateAdbKeyPair();
    final pub = generated.publicKey;
    final priv = generated.privateKey;
    final encoded = jsonEncode({
      'n': pub.modulus!.toString(),
      'e': pub.exponent!.toString(),
      'd': priv.privateExponent!.toString(),
      'p': priv.p!.toString(),
      'q': priv.q!.toString(),
    });
    await prefs.setString(_kRsaKeyJson, encoded);

    return AdbCrypto(
      keyPair: generated,
      adbKeyName: 'baba-tv-remote@flutter',
    );
  }

  // الاتصال الذكي بضغطة واحدة: يجرب العنوان المحفوظ ثم يبحث تلقائياً عبر mDNS
  Future<void> _smartConnect() async {
    if (!_isReady || _crypto == null || _isConnecting) return;

    HapticFeedback.mediumImpact();
    setState(() {
      _isConnecting = true;
      _statusText = 'جاري الاتصال بالتلفاز...';
    });

    await _disconnect(updateUi: false);

    // المحاولة 1: الاتصال بالعنوان والمنفذ المحفوظين سابقاً
    if (_savedIp.isNotEmpty) {
      final ok = await _tryConnect(_savedIp, _savedPort);
      if (ok) return;
    }

    // المحاولة 2: البحث التلقائي في الشبكة (mDNS) في حال تغير IP أو المنفذ
    if (mounted) {
      setState(() => _statusText = 'جاري البحث التلقائي عن التلفاز في الشبكة...');
    }

    final found = await _discoverTvsViaMdns();
    for (final tv in found) {
      final ok = await _tryConnect(tv.ip, tv.port);
      if (ok) {
        await _saveEndpoint(tv.ip, tv.port);
        return;
      }
    }

    if (mounted) {
      setState(() {
        _isConnected = false;
        _isConnecting = false;
        _statusText =
            'تعذر العثور على التلفاز. تأكد أنه يعمل وعلى نفس شبكة Wi-Fi';
      });
    }
  }

  Future<bool> _tryConnect(String ip, int port) async {
    try {
      final conn = AdbConnection(ip, port, _crypto!);
      final connected =
          await conn.connect().timeout(const Duration(seconds: 4));
      if (!connected) {
        await conn.disconnect();
        return false;
      }

      final shell = await conn.openShell().timeout(const Duration(seconds: 4));

      conn.onConnectionChanged.listen((active) {
        if (!active && mounted) {
          _stopKeyboardPolling();
          setState(() {
            _isConnected = false;
            _showKeyboard = false;
            _statusText = 'انقطع الاتصال بالتلفاز';
          });
        }
      });

      if (mounted) {
        setState(() {
          _connection = conn;
          _shell = shell;
          _isConnected = true;
          _isConnecting = false;
          _statusText = 'متصل بالتلفاز بنجاح';
        });
      }

      _startKeyboardPolling();
      return true;
    } catch (_) {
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

  // البحث التلقائي عن أجهزة Google TV / ADB في نفس شبكة Wi-Fi عبر mDNS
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
              .timeout(const Duration(seconds: 2))) {
            await for (final srv in client
                .lookup<SrvResourceRecord>(
                  ResourceRecordQuery.service(ptr.domainName),
                )
                .timeout(const Duration(seconds: 1))) {
              await for (final ipRec in client
                  .lookup<IPAddressResourceRecord>(
                    ResourceRecordQuery.addressIPv4(srv.target),
                  )
                  .timeout(const Duration(seconds: 1))) {
                final ip = ipRec.address.address;
                // إذا وجدنا خدمة Google TV بدون منفذ ADB نستخدم المنفذ القياسي 5555
                final port = service == '_androidtvremote2._tcp.local'
                    ? 5555
                    : srv.port;
                final key = '$ip:$port';
                if (seen.add(key)) {
                  final cleanName = ptr.domainName.split('.').first;
                  results.add(DiscoveredTv(name: cleanName, ip: ip, port: port));
                }
              }
            }
          }
        } catch (_) {
          // تجاهل انتهاء المهلة للخدمة الحالية والانتقال للخدمة التالية
        }
      }
    } catch (_) {
      // في حال منع الراوتر لبروتوكول mDNS
    } finally {
      client.stop();
    }

    return results;
  }

  // مراقبة خفيفة لاكتشاف ظهور مربع البحث على شاشة التلفاز تلقائياً
  void _startKeyboardPolling() {
    _stopKeyboardPolling();
    if (!_autoKeyboard) return;

    _keyboardPollTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _checkTvInputState(),
    );
  }

  void _stopKeyboardPolling() {
    _keyboardPollTimer?.cancel();
    _keyboardPollTimer = null;
  }

  Future<void> _checkTvInputState() async {
    if (!_isConnected || _connection == null || !_autoKeyboard) return;
    // لا نغلق الكيبورد تلقائياً إذا كان المستخدم يكتب فيه حالياً
    if (_textFocusNode.hasFocus) return;

    AdbStream? probe;
    try {
      probe = await _connection!
          .open('shell:dumpsys input_method | grep -i InputShown')
          .timeout(const Duration(seconds: 2));

      final buffer = StringBuffer();
      final sub = probe.onPayload.listen((bytes) {
        buffer.write(utf8.decode(bytes, allowMalformed: true));
      });

      await Future.delayed(const Duration(milliseconds: 500));
      await sub.cancel();
      await probe.sendClose();

      final output = buffer.toString().toLowerCase();
      if (output.contains('inputshown=true') && !_showKeyboard && mounted) {
        setState(() => _showKeyboard = true);
      } else if (output.contains('inputshown=false') &&
          _showKeyboard &&
          _textController.text.isEmpty &&
          mounted) {
        setState(() => _showKeyboard = false);
      }
    } catch (_) {
      try {
        await probe?.sendClose();
      } catch (_) {}
    }
  }

  // إرسال أمر زر معين للتلفاز
  Future<void> _sendKey(int keyCode, {bool? toggleKeyboard}) async {
    HapticFeedback.lightImpact();

    if (!_isConnected || _shell == null) {
      _showNotice('اضغط على زر "اتصال بالتلفاز" أولاً');
      return;
    }

    if (toggleKeyboard != null && _autoKeyboard) {
      setState(() => _showKeyboard = toggleKeyboard);
      if (!toggleKeyboard) _textFocusNode.unfocus();
    }

    try {
      await _shell!.writeString('input keyevent $keyCode\n');
      // التحقق من حالة حقل البحث بعد الضغط على "موافق" أو "بحث"
      if (_autoKeyboard && (keyCode == 23 || keyCode == 84)) {
        Future.delayed(
          const Duration(milliseconds: 700),
          _checkTvInputState,
        );
      }
    } catch (_) {
      setState(() {
        _isConnected = false;
        _statusText = 'فُقد الاتصال، اضغط على اتصال مرة أخرى';
      });
    }
  }

  // فتح تطبيق مباشر على Google TV (مثل يوتيوب أو نتفليكس)
  Future<void> _launchApp(String packageName, String appTitle) async {
    HapticFeedback.mediumImpact();
    if (!_isConnected || _shell == null) {
      _showNotice('اضغط على زر "اتصال بالتلفاز" أولاً');
      return;
    }

    setState(() => _showKeyboard = false);
    _textFocusNode.unfocus();

    try {
      await _shell!.writeString(
        'monkey -p $packageName -c android.intent.category.LEANBACK_LAUNCHER 1 || monkey -p $packageName 1\n',
      );
      _showNotice('جاري فتح $appTitle على التلفاز...');
    } catch (_) {
      _showNotice('تعذر فتح $appTitle');
    }
  }

  // إرسال نص من الكيبورد الذكي إلى التلفاز
  Future<void> _sendText({bool searchYoutube = false}) async {
    final raw = _textController.text.trim();
    if (raw.isEmpty) return;

    HapticFeedback.lightImpact();
    if (!_isConnected || _shell == null) {
      _showNotice('اضغط على زر "اتصال بالتلفاز" أولاً');
      return;
    }

    final hasArabic = RegExp(r'[\u0600-\u06FF]').hasMatch(raw);

    try {
      if (searchYoutube || hasArabic) {
        // البحث المباشر في يوتيوب يدعم اللغة العربية بشكل ممتاز عبر رابط Intent
        final encoded = Uri.encodeQueryComponent(raw);
        await _shell!.writeString(
          'am start -a android.intent.action.VIEW -d "https://www.youtube.com/results?search_query=$encoded"\n',
        );
        _showNotice(
          hasArabic && !searchYoutube
              ? 'تم إرسال البحث العربي مباشرة إلى يوتيوب'
              : 'جاري البحث في يوتيوب عن: $raw',
        );
      } else {
        // الإرسال المباشر لحقول الكتابة (يدعم الإنجليزية والأرقام)
        final escaped = raw
            .replaceAll(r'\', r'\\')
            .replaceAll('"', r'\"')
            .replaceAll("'", r"\'")
            .replaceAll('&', r'\&')
            .replaceAll(';', r'\;')
            .replaceAll('(', r'\(')
            .replaceAll(')', r'\)')
            .replaceAll(' ', '%s');
        await _shell!.writeString('input text "$escaped"\n');
        await _shell!.writeString('input keyevent 66\n'); // زر Enter
      }

      _textController.clear();
      _textFocusNode.unfocus();
      if (_autoKeyboard && mounted) {
        setState(() => _showKeyboard = false);
      }
    } catch (_) {
      _showNotice('تعذر إرسال النص إلى التلفاز');
    }
  }

  Future<void> _disconnect({bool updateUi = true}) async {
    _stopKeyboardPolling();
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
        _statusText = 'تم قطع الاتصال بالتلفاز';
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

  // الإعدادات التقنية المخفية (تستخدمها أنت مرة واحدة فقط)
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
        builder: (ctx, setSheetState) => Directionality(
          textDirection: TextDirection.rtl,
          child: Padding(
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
                  const Text(
                    'إعدادات الاتصال (للإعداد أول مرة)',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: TextField(
                          controller: ipCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'عنوان IP التلفاز',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: portCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'المنفذ',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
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
                    label: const Text('حفظ والاتصال الآن'),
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
                          label: Text(
                            scanning ? 'جاري البحث...' : 'بحث تلقائي (mDNS)',
                          ),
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
                          label: const Text('اقتران برمز PIN'),
                        ),
                      ),
                    ],
                  ),
                  if (discovered.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    const Text(
                      'الأجهزة المكتشفة على الشبكة:',
                      style: TextStyle(color: Colors.grey),
                    ),
                    const SizedBox(height: 6),
                    ...discovered.map(
                      (tv) => Card(
                        color: const Color(0xFF1F2937),
                        child: ListTile(
                          leading: const Icon(Icons.tv, color: Colors.greenAccent),
                          title: Text(tv.name),
                          subtitle: Text('${tv.ip}:${tv.port}'),
                          trailing: const Text('اختيار'),
                          onTap: () {
                            ipCtrl.text = tv.ip;
                            portCtrl.text = tv.port.toString();
                          },
                        ),
                      ),
                    ),
                  ],
                  const Divider(height: 28),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('إظهار الكيبورد تلقائياً عند البحث'),
                    subtitle: const Text('ويختفي تلقائياً عند الرجوع للتصفح'),
                    value: _autoKeyboard,
                    onChanged: (val) async {
                      final prefs = await SharedPreferences.getInstance();
                      await prefs.setBool(_kAutoKeyboard, val);
                      setState(() => _autoKeyboard = val);
                      setSheetState(() {});
                      if (val && _isConnected) {
                        _startKeyboardPolling();
                      } else {
                        _stopKeyboardPolling();
                      }
                    },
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
                      label: const Text('قطع الاتصال الحالي'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    ipCtrl.dispose();
    portCtrl.dispose();
  }

  // نافذة الاقتران اللاسلكي لأجهزة Android TV 11+ (تُستخدم مرة واحدة فقط)
  Future<void> _showWirelessPairingDialog(String defaultIp) async {
    final ipCtrl = TextEditingController(
      text: defaultIp.isEmpty ? _savedIp : defaultIp,
    );
    final portCtrl = TextEditingController();
    final codeCtrl = TextEditingController();

    await showDialog(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: const Text('اقتران لاسلكي برمز PIN'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'من التلفاز افتح: التصحيح اللاسلكي ← إقران الجهاز برمز الإقران',
                style: TextStyle(fontSize: 13, color: Colors.grey),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ipCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'عنوان IP التلفاز',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: portCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'منفذ الإقران (5 أرقام)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: codeCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'رمز الإقران (6 أرقام)',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () async {
                final ip = ipCtrl.text.trim();
                final pairPort = int.tryParse(portCtrl.text.trim()) ?? 0;
                final code = codeCtrl.text.trim();
                Navigator.pop(ctx);

                if (ip.isEmpty || pairPort == 0 || code.isEmpty || _crypto == null) {
                  _showNotice('يرجى ملء جميع الحقول بشكل صحيح');
                  return;
                }

                setState(() => _statusText = 'جاري الاقتران اللاسلكي...');
                try {
                  final ok = await AdbPairing.pair(ip, pairPort, code, _crypto!);
                  if (ok) {
                    await _saveEndpoint(ip, _savedPort);
                    _showNotice('تم الاقتران بنجاح! اضغط الآن على اتصال بالتلفاز');
                    setState(() => _statusText = 'تم الاقتران! اضغط اتصال بالتلفاز');
                  } else {
                    _showNotice('فشل الاقتران: تأكد من المنفذ والرمز');
                  }
                } catch (_) {
                  _showNotice('حدث خطأ أثناء الاقتران اللاسلكي');
                }
              },
              child: const Text('اقتران'),
            ),
          ],
        ),
      ),
    );

    ipCtrl.dispose();
    portCtrl.dispose();
    codeCtrl.dispose();
  }

  @override
  void dispose() {
    _disconnect(updateUi: false);
    _textController.dispose();
    _textFocusNode.dispose();
    super.dispose();
  }

  // زر دائري واضح بكتابة عربية أسفله
  Widget _labeledCircleButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color backgroundColor = const Color(0xFF1F2937),
    double size = 62,
  }) {
    return Column(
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
        Text(
          label,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: Color(0xFFD1D5DB),
          ),
        ),
      ],
    );
  }

  // زر اختصار مستطيل (يوتيوب، نتفليكس، صوتي، كيبورد)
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
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 6),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 22),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: const Color(0xFF161B22),
          elevation: 0,
          title: Row(
            children: [
              const Text(
                'ريموت التلفاز',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(width: 10),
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
                      size: 9,
                      color: _isConnected
                          ? Colors.greenAccent
                          : Colors.orangeAccent,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _isConnected ? 'متصل' : 'غير متصل',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: 'الإعدادات',
              icon: const Icon(Icons.settings),
              onPressed: _openSettingsSheet,
            ),
          ],
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            child: Column(
              children: [
                // 1. زر الاتصال الأخضر الكبير (يختفي تلقائياً بعد الاتصال)
                AnimatedSize(
                  duration: const Duration(milliseconds: 300),
                  child: _isConnected
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(bottom: 18),
                          child: Column(
                            children: [
                              SizedBox(
                                width: double.infinity,
                                height: 58,
                                child: ElevatedButton.icon(
                                  onPressed: _isConnecting ? null : _smartConnect,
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
                                  label: Text(
                                    _isConnecting
                                        ? 'جاري الاتصال...'
                                        : 'اتصال بالتلفاز',
                                    style: const TextStyle(
                                      fontSize: 19,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _statusText,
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

                // 2. لوحة المفاتيح الذكية (تظهر عند البحث وتختفي في التصفح)
                AnimatedSize(
                  duration: const Duration(milliseconds: 250),
                  child: !_showKeyboard
                      ? const SizedBox.shrink()
                      : Container(
                          margin: const EdgeInsets.only(bottom: 18),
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
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Row(
                                    children: [
                                      Icon(Icons.keyboard,
                                          color: Colors.lightBlueAccent,
                                          size: 20),
                                      SizedBox(width: 8),
                                      Text(
                                        'الكتابة والبحث على التلفاز',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 14,
                                        ),
                                      ),
                                    ],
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
                                  hintText: 'اكتب ما تريد البحث عنه...',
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
                                        backgroundColor:
                                            const Color(0xFFDC2626),
                                      ),
                                      icon: const Icon(Icons.play_circle_fill),
                                      label: const Text('بحث يوتيوب'),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: FilledButton.icon(
                                      onPressed: () => _sendText(),
                                      icon: const Icon(Icons.send),
                                      label: const Text('إرسال النص'),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                ),

                // 3. الصف العلوي السريع: تشغيل/إطفاء - الرئيسية - كتم
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _labeledCircleButton(
                      icon: Icons.power_settings_new,
                      label: 'تشغيل / إطفاء',
                      backgroundColor: const Color(0xFFDC2626),
                      onTap: () => _sendKey(26, toggleKeyboard: false),
                    ),
                    _labeledCircleButton(
                      icon: Icons.home,
                      label: 'الرئيسية',
                      onTap: () => _sendKey(3, toggleKeyboard: false),
                    ),
                    _labeledCircleButton(
                      icon: Icons.volume_off,
                      label: 'كتم الصوت',
                      onTap: () => _sendKey(164),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // 4. اختصارات سريعة: يوتيوب، نتفليكس، بحث صوتي، كيبورد
                Row(
                  children: [
                    _shortcutChip(
                      label: 'يوتيوب',
                      icon: Icons.play_circle_outline,
                      color: const Color(0xFFB91C1C),
                      onTap: () => _launchApp(
                        'com.google.android.youtube.tv',
                        'يوتيوب',
                      ),
                    ),
                    const SizedBox(width: 8),
                    _shortcutChip(
                      label: 'نتفليكس',
                      icon: Icons.movie_outlined,
                      color: const Color(0xFF7F1D1D),
                      onTap: () => _launchApp('com.netflix.ninja', 'نتفليكس'),
                    ),
                    const SizedBox(width: 8),
                    _shortcutChip(
                      label: 'صوتي',
                      icon: Icons.mic,
                      color: const Color(0xFF6D28D9),
                      onTap: () => _sendKey(219),
                    ),
                    const SizedBox(width: 8),
                    _shortcutChip(
                      label: 'كيبورد',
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
                const SizedBox(height: 24),

                // 5. لوحة الاتجاهات الكبيرة مع زر موافق في المنتصف
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: const Color(0xFF161B22),
                    borderRadius: BorderRadius.circular(36),
                  ),
                  child: Column(
                    children: [
                      _dpadBtn(Icons.keyboard_arrow_up, () => _sendKey(19)),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          // في RTL الأول يكون على اليمين
                          _dpadBtn(
                            Icons.keyboard_arrow_right,
                            () => _sendKey(22),
                          ),
                          const SizedBox(width: 14),
                          SizedBox(
                            width: 84,
                            height: 84,
                            child: ElevatedButton(
                              onPressed: () => _sendKey(23),
                              style: ElevatedButton.styleFrom(
                                shape: const CircleBorder(),
                                backgroundColor: const Color(0xFF2563EB),
                                foregroundColor: Colors.white,
                                elevation: 4,
                              ),
                              child: const Text(
                                'موافق',
                                style: TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                          // في RTL الأخير يكون على اليسار
                          _dpadBtn(
                            Icons.keyboard_arrow_left,
                            () => _sendKey(21),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      _dpadBtn(Icons.keyboard_arrow_down, () => _sendKey(20)),
                    ],
                  ),
                ),
                const SizedBox(height: 24),

                // 6. القسم السفلي: الصوت - الرجوع والوسائط - القنوات
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // عمود الصوت
                    Container(
                      padding: const EdgeInsets.symmetric(
                        vertical: 12,
                        horizontal: 14,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF161B22),
                        borderRadius: BorderRadius.circular(28),
                      ),
                      child: Column(
                        children: [
                          IconButton(
                            iconSize: 32,
                            icon: const Icon(Icons.add),
                            onPressed: () => _sendKey(24),
                          ),
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 6),
                            child: Text(
                              'الصوت',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.grey,
                              ),
                            ),
                          ),
                          IconButton(
                            iconSize: 32,
                            icon: const Icon(Icons.remove),
                            onPressed: () => _sendKey(25),
                          ),
                        ],
                      ),
                    ),

                    // عمود الوسط: رجوع + بحث + تشغيل/إيقاف
                    Column(
                      children: [
                        _labeledCircleButton(
                          icon: Icons.arrow_back,
                          label: 'رجوع',
                          backgroundColor: const Color(0xFF374151),
                          onTap: () => _sendKey(4, toggleKeyboard: false),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            _labeledCircleButton(
                              icon: Icons.search,
                              label: 'بحث',
                              size: 54,
                              onTap: () {
                                _sendKey(84, toggleKeyboard: true);
                                Future.delayed(
                                  const Duration(milliseconds: 200),
                                  () => _textFocusNode.requestFocus(),
                                );
                              },
                            ),
                            const SizedBox(width: 14),
                            _labeledCircleButton(
                              icon: Icons.play_arrow,
                              label: 'تشغيل',
                              size: 54,
                              onTap: () => _sendKey(85),
                            ),
                          ],
                        ),
                      ],
                    ),

                    // عمود القنوات
                    Container(
                      padding: const EdgeInsets.symmetric(
                        vertical: 12,
                        horizontal: 14,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF161B22),
                        borderRadius: BorderRadius.circular(28),
                      ),
                      child: Column(
                        children: [
                          IconButton(
                            iconSize: 32,
                            icon: const Icon(Icons.keyboard_arrow_up),
                            onPressed: () => _sendKey(166),
                          ),
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 6),
                            child: Text(
                              'القناة',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.grey,
                              ),
                            ),
                          ),
                          IconButton(
                            iconSize: 32,
                            icon: const Icon(Icons.keyboard_arrow_down),
                            onPressed: () => _sendKey(167),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _dpadBtn(IconData icon, VoidCallback onTap) {
    return SizedBox(
      width: 66,
      height: 66,
      child: ElevatedButton(
        onPressed: onTap,
        style: ElevatedButton.styleFrom(
          shape: const CircleBorder(),
          padding: EdgeInsets.zero,
          backgroundColor: const Color(0xFF27303F),
          foregroundColor: Colors.white,
        ),
        child: Icon(icon, size: 34),
      ),
    );
  }
}
