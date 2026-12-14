import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bluetooth_serial_plus/flutter_bluetooth_serial_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:just_audio/just_audio.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:installed_apps/installed_apps.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const CarismaApp());
}

class CarismaApp extends StatelessWidget {
  const CarismaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(scaffoldBackgroundColor: Colors.black),
      home: const CarDashboardScreen(),
    );
  }
}

class CarDashboardScreen extends StatefulWidget {
  const CarDashboardScreen({super.key});

  @override
  State<CarDashboardScreen> createState() => _CarDashboardScreenState();
}

class _CarDashboardScreenState extends State<CarDashboardScreen>
    with TickerProviderStateMixin {
  final AudioPlayer _audio = AudioPlayer();
  StreamSubscription<PlayerState>? _audioSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  List<File> _tracks = [];
  int _trackIndex = -1;
  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  BluetoothConnection? _obd;
  StreamSubscription<Uint8List>? _obdSub;
  bool _obdOk = false, _connecting = false;
  String _obdStatus = "OBD Aranıyor";
  int _speed = 0, _rpm = 0, _temp = 0, _load = 0;
  double _stft = 0.0, _ltft = 0.0;
  String _volt = "0.0 V", _clock = "", _date = "";

  String _buf = "", _lastCmd = "", _dtcBuf = "";
  Timer? _pollTimer, _reconnTimer, _clockTimer;
  int _pollIdx = 0, _pSpeed = 0, _pRpm = 0, _pTemp = 0, _pLoad = 0;
  double _pStft = 0.0, _pLtft = 0.0;
  String _pVolt = "0.0 V";
  List<String> _dtcs = [];
  bool _polling = false;
  bool _dtcReading = false;

  String _customText = "MITSUBISHI CARISMA";
  int _textStyleIdx = 0;
  int _textColorIdx = 0;
  int _teamIdx = 0;

  String _carState = "closed";
  int _carColorIdx = 0;
  late AnimationController _carAnim;
  late AnimationController _waveCtrl;
  late Animation<double> _waveAnim;

  static const Color _accentColor = Color(0xFF66D9FF);
  static const Color _softLineColor = Color(0xFF335566);

  static const List<Color> _carColors = [
    Colors.transparent,
    Colors.white,
    Colors.black,
    Colors.red,
    Colors.blue,
    Colors.green,
    Colors.amber,
  ];

  final List<Map<String, dynamic>> _teams = [
    {'name': 'Beşiktaş', 'asset': 'assets/bjk_logo.png'},
    {'name': 'Galatasaray', 'asset': 'assets/gs_logi.png'},
    {'name': 'Fenerbahçe', 'asset': 'assets/fb_logo.png'},
    {'name': 'Trabzonspor', 'asset': 'assets/ts_logo.png'},
  ];
  @override
void initState() {
  super.initState();
  _loadPrefs();
  _updateClock();
  _clockTimer =
      Timer.periodic(const Duration(seconds: 1), (_) => _updateClock());
  _startServices();
  _audioSub = _audio.playerStateStream.listen((st) {
    if (mounted) setState(() => _isPlaying = st.playing);
    if (st.processingState == ProcessingState.completed && _tracks.isNotEmpty) {
      _playTrack(_trackIndex + 1);
    }
  });
  _posSub = _audio.positionStream.listen((pos) {
    if (mounted) setState(() => _position = pos);
  });
  _durSub = _audio.durationStream.listen((dur) {
    if (mounted) setState(() => _duration = dur ?? Duration.zero);
  });

  _waveCtrl = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  )..repeat(reverse: true);
  _waveAnim = CurvedAnimation(parent: _waveCtrl, curve: Curves.easeInOut);

  _carAnim = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  )..repeat();
}

@override
void dispose() {
  _pollTimer?.cancel();
  _reconnTimer?.cancel();
  _clockTimer?.cancel();
  _audioSub?.cancel();
  _posSub?.cancel();
  _durSub?.cancel();
  _obdSub?.cancel();
  _waveCtrl.dispose();
  _carAnim.dispose();
  _audio.dispose();
  _obd?.close().catchError((_) {});
  super.dispose();
}

Future<void> _loadPrefs() async {
  final sp = await SharedPreferences.getInstance();
  if (!mounted) return;
  setState(() {
    _customText = sp.getString('custom_text') ?? "MITSUBISHI CARISMA";
    _textStyleIdx = sp.getInt('text_style_idx') ?? 0;
    _textColorIdx = sp.getInt('text_color_idx') ?? 0;
    _teamIdx = (sp.getInt('team_idx') ?? 0) % _teams.length;
    _carColorIdx = (sp.getInt('car_color_idx') ?? 0) % _carColors.length;
  });
}

void _updateClock() {
  final now = DateTime.now();
  const months = [
    "Ocak", "Şubat", "Mart", "Nisan", "Mayıs", "Haziran",
    "Temmuz", "Ağustos", "Eylül", "Ekim", "Kasım", "Aralık"
  ];
  const days = [
    "Pazartesi", "Salı", "Çarşamba", "Perşembe",
    "Cuma", "Cumartesi", "Pazar"
  ];
  final t =
      "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
  final d = "${now.day} ${months[now.month - 1]} ${days[now.weekday - 1]}";
  if (mounted && (t != _clock || d != _date)) {
    setState(() {
      _clock = t;
      _date = d;
    });
  }
}
  Future<void> _startServices() async {
  final perms = <Permission>[
    Permission.audio,
    Permission.bluetoothConnect,
    Permission.bluetoothScan,
  ];
  if (await Permission.storage.isDenied) perms.add(Permission.storage);
  if (await Permission.manageExternalStorage.isDenied) {
    perms.add(Permission.manageExternalStorage);
  }
  await perms.request();

  await _scanAudioFiles();
  await _initObdLink();
  _reconnTimer = Timer.periodic(const Duration(seconds: 5), (_) {
    if (!_obdOk && !_connecting) _initObdLink();
  });
}

Future<void> _openBtAudio() async {
  await _audio.pause().catchError((_) {});
  final apps = await InstalledApps.getInstalledApps(true, false);
  for (final a in apps) {
    if (RegExp(r'bt\s*music|bluetooth|btmusic|a2dp', caseSensitive: false)
        .hasMatch("${a.name} ${a.packageName}")) {
      await InstalledApps.startApp(a.packageName);
      return;
    }
  }
  if (mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("Bluetooth ses uygulaması bulunamadı")),
    );
  }
}

Future<void> _initObdLink() async {
  if (_connecting) return;
  _connecting = true;
  try {
    await _obdSub?.cancel();
    await _obd?.close().catchError((_) {});
    _obd = null;

    final sp = await SharedPreferences.getInstance();
    String? mac = sp.getString('obd_mac_address');
    if (mac == null) {
      for (final d in await FlutterBluetoothSerial.instance.getBondedDevices()) {
        if (RegExp(r'OBD|ELM|V-LINK', caseSensitive: false)
            .hasMatch(d.name ?? '')) {
          mac = d.address;
          await sp.setString('obd_mac_address', mac);
          break;
        }
      }
    }

    if (mac == null) {
      if (mounted) setState(() => _obdStatus = "Cihaz Seç");
      return;
    }

    if (mounted) setState(() => _obdStatus = "Bağlanıyor...");
    _obd = await BluetoothConnection.toAddress(mac);
    if (mounted) {
      setState(() {
        _obdOk = true;
        _obdStatus = "OBD Bağlı";
      });
    }

    _obdSub = _obd!.input!.listen(_handleIncoming);
    _obdSub?.onDone(() {
      if (mounted) {
        setState(() {
          _obdOk = false;
          _obdStatus = "Koptu";
        });
      }
      _pollTimer?.cancel();
      _obd = null;
    });

    for (final c in ["ATZ", "ATE0", "ATL0", "ATSP0"]) {
      await _writeObd(c);
      await Future.delayed(Duration(milliseconds: c == "ATZ" ? 1200 : 300));
    }
    await _writeObd("0100");
    await Future.delayed(const Duration(milliseconds: 300));

    const q = ["010D", "010C", "0105", "0104", "0106", "0107", "ATRV"];
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 350), (_) async {
      if (!_obdOk || _polling || _dtcReading) return;
      _polling = true;
      try {
        await _writeObd(q[_pollIdx++ % q.length]);
        if (mounted) {
          setState(() {
            _speed = _pSpeed;
            _rpm = _pRpm;
            _temp = _pTemp;
            _load = _pLoad;
            _stft = _pStft;
            _ltft = _pLtft;
            _volt = _pVolt;
          });
        }
      } finally {
        _polling = false;
      }
    });
  } catch (e) {
    debugPrint("OBD init hatası: $e");
    if (mounted) {
      setState(() {
        _obdOk = false;
        _obdStatus = "Bekleniyor";
      });
    }
  } finally {
    _connecting = false;
  }
}

Future<void> _writeObd(String cmd) async {
  if (_obd != null && _obd!.isConnected) {
    _lastCmd = cmd;
    _obd!.output.add(Uint8List.fromList(utf8.encode("$cmd\r")));
    await _obd!.output.allSent;
  }
}

Future<void> _readDtcs() async {
  if (!_obdOk || _dtcReading) return;
  _dtcReading = true;
  _dtcBuf = "";
  try {
    await _writeObd("03");
    await Future.delayed(const Duration(milliseconds: 800));
  } finally {
    _dtcReading = false;
  }
}
  void _handleIncoming(Uint8List data) {
  _buf += utf8.decode(data, allowMalformed: true);
  if (_buf.contains('>')) {
    final clean = _buf.replaceAll(RegExp(r'[>\r\n]'), ' ').trim();
    _buf = "";
    if (_lastCmd == "03") {
      _dtcBuf += " $clean";
      if (_dtcBuf.contains("43")) {
        _decodeDtcs(_dtcBuf);
        _dtcBuf = "";
      }
    } else {
      _decodeObd(clean);
    }
  }
}

void _decodeObd(String txt) {
  if (!mounted) return;
  if (_lastCmd == "04" && txt.contains("44")) {
    setState(() => _dtcs = []);
    return;
  }
  if (_lastCmd == "ATRV") {
    final v = RegExp(r'(\d+\.\d+)\s*V').firstMatch(txt);
    if (v != null) _pVolt = "${v.group(1)} V";
    return;
  }
  final b = txt.split(RegExp(r'\s+')).where((x) => x.length == 2).toList();
  int? pid(String id, [int o = 0]) {
    for (int i = 0; i < b.length - 1; i++) {
      if (b[i].toUpperCase() == "41" &&
          b[i + 1].toUpperCase() == id &&
          i + 2 + o < b.length) {
        return int.tryParse(b[i + 2 + o], radix: 16);
      }
    }
    return null;
  }

  final s = pid("0D");
  if (s != null) _pSpeed = s;
  final r1 = pid("0C", 0), r2 = pid("0C", 1);
  if (r1 != null && r2 != null) _pRpm = ((r1 * 256) + r2) ~/ 4;
  final t = pid("05");
  if (t != null) _pTemp = t - 40;
  final l = pid("04");
  if (l != null) _pLoad = (l * 100) ~/ 255;
  final st = pid("06");
  if (st != null) _pStft = ((st - 128) * 100.0) / 128.0;
  final lt = pid("07");
  if (lt != null) _pLtft = ((lt - 128) * 100.0) / 128.0;
}

void _decodeDtcs(String raw) {
  final hex = raw.split(RegExp(r'\s+')).where((x) => x.length == 2).toList();
  final res = <String>[];
  int i = hex.indexWhere((e) => e.toUpperCase() == "43") + 1;
  while (i > 0 && i + 1 < hex.length) {
    final a = int.tryParse(hex[i], radix: 16) ?? 0;
    final b = int.tryParse(hex[i + 1], radix: 16) ?? 0;
    if (a == 0 && b == 0) break;
    res.add(
        "${["P", "C", "B", "U"][a >> 6]}${(((a & 0x3F) << 4) | b).toRadixString(16).toUpperCase().padLeft(3, '0')}");
    i += 2;
  }
  if (mounted) setState(() => _dtcs = res);
}

Future<void> _scanAudioFiles() async {
  final Set<File> out = {};
  for (final p in [
    '/storage/emulated/0/Music',
    '/storage/emulated/0/Download',
    '/storage/emulated/0',
  ]) {
    final d = Directory(p);
    if (await d.exists()) {
      await for (final f in d.list(recursive: p != '/storage/emulated/0')) {
        if (f is File &&
            RegExp(r'\.(mp3|m4a|wav|flac)$', caseSensitive: false)
                .hasMatch(f.path)) {
          out.add(f);
        }
      }
    }
  }
  if (mounted) setState(() => _tracks = out.toList());
}

Future<void> _playTrack(int idx) async {
  if (_tracks.isEmpty) return;
  _trackIndex = idx < 0 ? _tracks.length - 1 : idx % _tracks.length;
  setState(() {});
  await _audio.setFilePath(_tracks[_trackIndex].path);
  await _audio.play();
}
  TextStyle _getCustomTextStyle() {
  const colors = [
    Color(0xFF66D9FF),
    Colors.white,
    Colors.lightGreenAccent,
    Colors.amberAccent,
    Colors.purpleAccent,
  ];
  final c = colors[_textColorIdx % colors.length];
  switch (_textStyleIdx % 4) {
    case 1:
      return TextStyle(
          fontSize: 16,
          fontStyle: FontStyle.italic,
          fontWeight: FontWeight.w900,
          letterSpacing: 3,
          color: c);
    case 2:
      return TextStyle(
          fontSize: 15,
          fontFamily: 'monospace',
          fontWeight: FontWeight.bold,
          letterSpacing: 2,
          color: c);
    case 3:
      return TextStyle(
          fontSize: 17,
          fontWeight: FontWeight.w300,
          letterSpacing: 5,
          color: c);
    default:
      return TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w900,
          letterSpacing: 2,
          color: c);
  }
}

void _editCustomText() {
  final ctrl = TextEditingController(text: _customText);
  showDialog(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (ctx, setDialogState) => AlertDialog(
        backgroundColor: Colors.black,
        title: const Text("Özel Yazı & Stil",
            style: TextStyle(color: _accentColor)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: ctrl,
            style: const TextStyle(color: Colors.white),
            decoration:
                const InputDecoration(hintText: "Örn: MITSUBISHI CARISMA"),
          ),
          const SizedBox(height: 10),
          Wrap(spacing: 6, children: [
            _presetChip("CARISMA", ctrl, setDialogState),
            _presetChip("MITSUBISHI", ctrl, setDialogState),
            _presetChip("İyi Yolculuklar", ctrl, setDialogState),
          ]),
          const SizedBox(height: 10),
          Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
            ElevatedButton(
              onPressed: () {
                setDialogState(() => _textStyleIdx = (_textStyleIdx + 1) % 4);
                setState(() {});
              },
              child: const Text("Yazı Tipi"),
            ),
            ElevatedButton(
              onPressed: () {
                setDialogState(
                    () => _textColorIdx = (_textColorIdx + 1) % 5);
                setState(() {});
              },
              child: const Text("Renk"),
            ),
          ]),
        ]),
        actions: [
          TextButton(
            onPressed: () async {
              final sp = await SharedPreferences.getInstance();
              await sp.setString('custom_text', ctrl.text);
              await sp.setInt('text_style_idx', _textStyleIdx);
              await sp.setInt('text_color_idx', _textColorIdx);
              if (mounted) {
                setState(() => _customText = ctrl.text);
                Navigator.pop(context);
              }
              Future.microtask(() => ctrl.dispose());
            },
            child:
                const Text("Kaydet", style: TextStyle(color: _accentColor)),
          ),
        ],
      ),
    ),
  );
}

Widget _presetChip(String label, TextEditingController ctrl,
    StateSetter setDialogState) {
  return ActionChip(
    backgroundColor: _accentColor.withValues(alpha: 0.15),
    label: Text(label, style: const TextStyle(fontSize: 11, color: Colors.white)),
    onPressed: () {
      ctrl.text = label;
      setDialogState(() {});
    },
  );
}

String _carAsset(String state) {
  switch (state) {
    case "door":
      return 'assets/carisma_door.png';
    case "door2":
      return 'assets/carisma_door2.png';
    case "hood":
      return 'assets/carisma_hood.png';
    case "trunk":
      return 'assets/carisma_trunk.png';
    default:
      return 'assets/carisma.png';
  }
}

void _changeCarColor() async {
  setState(() => _carColorIdx = (_carColorIdx + 1) % _carColors.length);
  final sp = await SharedPreferences.getInstance();
  await sp.setInt('car_color_idx', _carColorIdx);
}

String _carColorName(int idx) {
  switch (idx) {
    case 1:
      return "Beyaz";
    case 2:
      return "Siyah";
    case 3:
      return "Kırmızı";
    case 4:
      return "Mavi";
    case 5:
      return "Yeşil";
    case 6:
      return "Sarı";
    default:
      return "Orijinal";
  }
}
  Widget _bmwGaugePanel() {
  return LayoutBuilder(
    builder: (context, constraints) {
      return Stack(
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _CapsulePainter(
                speedRatio: (_speed / 240).clamp(0.0, 1.0),
                rpmRatio: (_rpm / 8000).clamp(0.0, 1.0),
                accentColor: _accentColor,
                lineColor: _softLineColor,
              ),
            ),
          ),
          // Sol: Hız
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: constraints.maxWidth * 0.32,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text("$_speed",
                    style: const TextStyle(
                        fontSize: 64,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        height: 1.0)),
                const Text("km/h",
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: _accentColor)),
                const SizedBox(height: 14),
                Container(height: 2, width: 100, color: _softLineColor),
                const SizedBox(height: 10),
                Text("Hararet: $_temp°C",
                    style: const TextStyle(
                        fontSize: 12, color: Colors.white70)),
                Text("Yük: %$_load",
                    style: const TextStyle(
                        fontSize: 12, color: Colors.white70)),
              ],
            ),
          ),
          // Sağ: RPM
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: constraints.maxWidth * 0.32,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text("${(_rpm / 1000).toStringAsFixed(1)}",
                    style: const TextStyle(
                        fontSize: 64,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        height: 1.0)),
                const Text("x1000/min",
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: _accentColor)),
                const SizedBox(height: 14),
                Container(height: 2, width: 100, color: _softLineColor),
                const SizedBox(height: 10),
                Text("$_volt • STFT ${_stft.toStringAsFixed(0)}%",
                    style: const TextStyle(
                        fontSize: 12, color: Colors.white70)),
              ],
            ),
          ),
          Positioned.fill(
  child: Column(
    children: [
      const SizedBox(height: 8),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            _obdOk ? Icons.link : Icons.link_off,
            size: 14,
            color: _obdOk
                ? Colors.greenAccent
                : (_connecting
                    ? Colors.amberAccent
                    : Colors.redAccent),
          ),
          const SizedBox(width: 6),
          Text(_clock,
              style: const TextStyle(
                  fontSize: 34,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                  height: 1.0)),
        ],
      ),
      Text(_date,
          style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: _accentColor)),
      const SizedBox(height: 4),
      GestureDetector(
        onTap: _editCustomText,
        child: Text(_customText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _getCustomTextStyle()),
      ),
      Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Stack(
            alignment: Alignment.center,
            children: [
              GestureDetector(
                onTap: () {
                  setState(() {
                    const states = ["closed", "door", "door2", "hood", "trunk"];
                    final idx = states.indexOf(_carState);
                    _carState = states[(idx + 1) % states.length];
                  });
                },
                onDoubleTap: () {
                  setState(() => _carState = "closed");
                },
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 400),
                  child: ColorFiltered(
                    colorFilter: ColorFilter.mode(
                      _carColors[_carColorIdx],
                      _carColorIdx == 0
                          ? BlendMode.dst
                          : BlendMode.color,
                    ),
                    child: Image.asset(
                      _carAsset(_carState),
                      key: ValueKey(_carState),
                      fit: BoxFit.contain,
                      errorBuilder: (_, __, ___) => const Icon(
                          Icons.directions_car,
                          size: 80,
                          color: _accentColor),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
                      GestureDetector(
                  onTap: _showSongsModal,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 3),
                    decoration: BoxDecoration(
                        color: Colors.white10,
                        borderRadius: BorderRadius.circular(12)),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.music_note,
                              size: 14, color: _accentColor),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                                (_trackIndex >= 0 &&
                                        _trackIndex < _tracks.length)
                                    ? _tracks[_trackIndex]
                                        .path
                                        .split('/')
                                        .last
                                        .replaceAll(
                                            RegExp(
                                                r'\.(mp3|m4a|wav|flac)$',
                                                caseSensitive: false),
                                            '')
                                    : "Müzik Seçilmedi",
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.white,
                                    fontWeight: FontWeight.w500)),
                          ),
                        ]),
                        if (_duration.inMilliseconds > 0)
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: SizedBox(
                              width: 120,
                              height: 2,
                              child: LinearProgressIndicator(
                                value: _position.inMilliseconds /
                                    _duration.inMilliseconds,
                                backgroundColor: Colors.white12,
                                valueColor: const AlwaysStoppedAnimation<Color>(
                                    _accentColor),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      AnimatedBuilder(
                        animation: _waveAnim,
                        builder: (context, child) {
                          final wave =
                              math.sin(_waveAnim.value * math.pi * 2);
                          return Transform(
                            alignment: Alignment.center,
                            transform: Matrix4.identity()
                              ..setEntry(3, 2, 0.0015)
                              ..rotateZ(wave * 0.06)
                              ..scale(1.0 + wave * 0.05),
                            child: child,
                          );
                        },
                        child: const CircleAvatar(
                          radius: 30,
                          backgroundColor: Colors.black,
                          backgroundImage: AssetImage('assets/tr_flag.png'),
                        ),
                      ),
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.navigation,
                              color: _accentColor),
                          onPressed: () => InstalledApps.startApp(
                              "com.google.android.apps.maps")),
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                              _isPlaying
                                  ? Icons.pause
                                  : Icons.play_arrow,
                              color: Colors.white),
                          onPressed: () => _isPlaying
                              ? _audio.pause()
                              : (_trackIndex < 0
                                  ? _playTrack(0)
                                  : _audio.play())),
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.queue_music,
                              color: Colors.white),
                          onPressed: _showSongsModal),
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.bluetooth_audio,
                              color: Colors.lightBlueAccent),
                          onPressed: _openBtAudio),
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.build_circle,
                              color: _dtcs.isEmpty
                                  ? Colors.white54
                                  : Colors.redAccent),
                          onPressed: _showDtcModal),
                      // Renk Butonu
                      GestureDetector(
                        onTap: _changeCarColor,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: _carColorIdx == 0
                                ? Colors.white12
                                : _carColors[_carColorIdx],
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: Colors.white54, width: 1),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.palette,
                                size: 16,
                                color: _carColorIdx == 0 ||
                                        _carColorIdx == 2 ||
                                        _carColorIdx == 4
                                    ? Colors.white
                                    : Colors.black,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _carColorIdx == 0
                                    ? "Renk"
                                    : _carColorName(_carColorIdx),
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                  color: _carColorIdx == 0 ||
                                          _carColorIdx == 2 ||
                                          _carColorIdx == 4
                                      ? Colors.white
                                      : Colors.black,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF1F3A3E),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 4),
                          minimumSize: const Size(0, 32),
                        ),
                        onPressed: _showAppsModal,
                        child: const Text("MENÜ"),
                      ),
                      GestureDetector(
                        onTap: () async {
                          setState(() =>
                              _teamIdx = (_teamIdx + 1) % _teams.length);
                          (await SharedPreferences.getInstance())
                              .setInt('team_idx', _teamIdx);
                        },
                        child: AnimatedBuilder(
                          animation: _waveAnim,
                          builder: (context, child) {
                            final wave = math.sin(
                                _waveAnim.value * math.pi * 2 + 1.5);
                            return Transform(
                              alignment: Alignment.center,
                              transform: Matrix4.identity()
                                ..setEntry(3, 2, 0.0015)
                                ..rotateZ(wave * 0.05)
                                ..scale(1.0 + wave * 0.05),
                              child: child,
                            );
                          },
                          child: CircleAvatar(
                            radius: 30,
                            backgroundColor: Colors.black,
                            backgroundImage:
                                AssetImage(_teams[_teamIdx]['asset']),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
  }
    void _showSongsModal() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black,
      builder: (_) => ListView.builder(
        itemCount: _tracks.length,
        itemBuilder: (_, idx) => ListTile(
          title: Text(_tracks[idx].path.split('/').last,
              style: TextStyle(
                  color: idx == _trackIndex
                      ? _accentColor
                      : Colors.white)),
          trailing: idx == _trackIndex
              ? const Icon(Icons.volume_up, color: _accentColor)
              : null,
          onTap: () {
            _playTrack(idx);
            Navigator.pop(context);
          },
        ),
      ),
    );
  }

  void _showDtcModal() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => Padding(
          padding: const EdgeInsets.all(16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              const Text("Arıza Kodları (DTC)",
                  style: TextStyle(
                      color: _accentColor,
                      fontSize: 18,
                      fontWeight: FontWeight.bold)),
              Row(children: [
                TextButton(
                  onPressed: () async {
                    await _readDtcs();
                    setModalState(() {});
                    if (mounted) setState(() {});
                  },
                  child: const Text("Oku"),
                ),
                TextButton(
                  onPressed: () async {
                    await _writeObd("04");
                    await Future.delayed(const Duration(milliseconds: 500));
                    if (mounted) setState(() => _dtcs = []);
                    setModalState(() {});
                  },
                  child: const Text("Temizle",
                      style: TextStyle(color: Colors.redAccent)),
                ),
              ]),
            ]),
            const Divider(color: Colors.white24),
            _dtcs.isEmpty
                ? const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text("Arıza kodu yok",
                        style: TextStyle(color: Colors.white54)),
                  )
                : Column(
                    children: _dtcs
                        .map((d) => ListTile(
                              dense: true,
                              leading: const Icon(Icons.error_outline,
                                  color: Colors.redAccent),
                              title: Text(d,
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold)),
                            ))
                        .toList(),
                  ),
          ]),
        ),
      ),
    );
  }

  void _showAppsModal() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black,
      builder: (ctx) => FutureBuilder(
        future: InstalledApps.getInstalledApps(true, false),
        builder: (_, snap) => !snap.hasData
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                children: snap.data!
                    .map((app) => ListTile(
                          title: Text(app.name),
                          onTap: () {
                            InstalledApps.startApp(app.packageName);
                            Navigator.pop(ctx);
                          },
                        ))
                    .toList(),
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: _bmwGaugePanel(),
      ),
    );
  }
}
class _CapsulePainter extends CustomPainter {
  final double speedRatio;
  final double rpmRatio;
  final Color accentColor;
  final Color lineColor;

  _CapsulePainter({
    required this.speedRatio,
    required this.rpmRatio,
    required this.accentColor,
    required this.lineColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // Arka plan devre çizgileri
    final circuitPaint = Paint()
      ..color = accentColor.withValues(alpha: 0.12)
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;

    final dotPaint = Paint()
      ..color = accentColor.withValues(alpha: 0.25)
      ..style = PaintingStyle.fill;

    for (double y = size.height * 0.08; y < size.height * 0.92; y += size.height * 0.11) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), circuitPaint);
    }
    for (double x = size.width * 0.05; x < size.width; x += size.width * 0.09) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height * 0.92), circuitPaint);
    }

    // ================= SOL HİLAL (HIZ) =================
    final leftCenter = Offset(size.width * 0.16, size.height * 0.44);
    final leftRadius = size.height * 0.38;
    final leftRect = Rect.fromCircle(center: leftCenter, radius: leftRadius);

    final leftArcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..color = Colors.white70
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(leftRect, math.pi * 0.5, math.pi * 1.2, false, leftArcPaint);

    final leftGlowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 16
      ..color = accentColor.withValues(alpha: 0.2)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 16);
    canvas.drawArc(leftRect, math.pi * 0.5, math.pi * 1.2, false, leftGlowPaint);

    final leftInnerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = accentColor.withValues(alpha: 0.5);
    canvas.drawArc(leftRect.deflate(10), math.pi * 0.5, math.pi * 1.2, false,
        leftInnerPaint);

    final tickPaint = Paint()
      ..color = accentColor.withValues(alpha: 0.5)
      ..strokeWidth = 2;
    for (int i = 0; i <= 8; i++) {
      final angle = math.pi * 0.5 + math.pi * 1.2 * (i / 8);
      final inner = Offset(
        leftCenter.dx + (leftRadius - 4) * math.cos(angle),
        leftCenter.dy + (leftRadius - 4) * math.sin(angle),
      );
      final outer = Offset(
        leftCenter.dx + (leftRadius + 8) * math.cos(angle),
        leftCenter.dy + (leftRadius + 8) * math.sin(angle),
      );
      canvas.drawLine(inner, outer, tickPaint);
    }

    if (speedRatio > 0.01) {
      final speedColor = Color.lerp(
        const Color(0xFF66D9FF),
        const Color(0xFF00E5FF),
        speedRatio,
      )!;
      final fillPaint = Paint()
        ..color = speedColor.withValues(alpha: 0.15 + 0.35 * speedRatio)
        ..style = PaintingStyle.fill;
      canvas.drawArc(
          leftRect.deflate(4),
          math.pi * 0.5,
          math.pi * 1.2 * speedRatio,
          true,
          fillPaint);

      final activeArcPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6 + 4 * speedRatio
        ..color = speedColor.withValues(alpha: 0.7 + 0.3 * speedRatio)
        ..strokeCap = StrokeCap.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 2 + 4 * speedRatio);
      canvas.drawArc(
          leftRect, math.pi * 0.5, math.pi * 1.2 * speedRatio, false, activeArcPaint);
    }

    // ================= SAĞ HİLAL (RPM) =================
    final rightCenter = Offset(size.width * 0.84, size.height * 0.44);
    final rightRadius = size.height * 0.38;
    final rightRect = Rect.fromCircle(center: rightCenter, radius: rightRadius);

    final rightArcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..color = Colors.white70
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rightRect, math.pi * 0.3, math.pi * 1.2, false, rightArcPaint);

    final rightGlowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 16
      ..color = accentColor.withValues(alpha: 0.2)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 16);
    canvas.drawArc(rightRect, math.pi * 0.3, math.pi * 1.2, false, rightGlowPaint);

    final rightInnerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = accentColor.withValues(alpha: 0.5);
    canvas.drawArc(rightRect.deflate(10), math.pi * 0.3, math.pi * 1.2, false,
        rightInnerPaint);

    for (int i = 0; i <= 8; i++) {
      final angle = math.pi * 0.3 - math.pi * 1.2 * (i / 8);
      final inner = Offset(
        rightCenter.dx + (rightRadius - 4) * math.cos(angle),
        rightCenter.dy + (rightRadius - 4) * math.sin(angle),
      );
      final outer = Offset(
        rightCenter.dx + (rightRadius + 8) * math.cos(angle),
        rightCenter.dy + (rightRadius + 8) * math.sin(angle),
      );
      canvas.drawLine(inner, outer, tickPaint);
    }

    if (rpmRatio > 0.01) {
      final rpmColor = rpmRatio < 0.85
          ? Color.lerp(const Color(0xFF66D9FF), const Color(0xFF00E5FF),
              rpmRatio / 0.85)!
          : Color.lerp(const Color(0xFFFF6B6B), const Color(0xFFFF1744),
              (rpmRatio - 0.85) / 0.15)!;
      final fillPaint = Paint()
        ..color = rpmColor.withValues(alpha: 0.15 + 0.35 * rpmRatio)
        ..style = PaintingStyle.fill;
      canvas.drawArc(
          rightRect.deflate(4),
          math.pi * 0.3,
          -math.pi * 1.2 * rpmRatio,
          true,
          fillPaint);

      final activeArcPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6 + 4 * rpmRatio
        ..color = rpmColor.withValues(alpha: 0.7 + 0.3 * rpmRatio)
        ..strokeCap = StrokeCap.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 2 + 4 * rpmRatio);
      canvas.drawArc(
          rightRect, math.pi * 0.3, -math.pi * 1.2 * rpmRatio, false, activeArcPaint);
    }

    // Köşe noktaları
    final corners = [
      Offset(size.width * 0.04, size.height * 0.15),
      Offset(size.width * 0.04, size.height * 0.78),
      Offset(size.width * 0.96, size.height * 0.15),
      Offset(size.width * 0.96, size.height * 0.78),
    ];
    for (final c in corners) {
      canvas.drawCircle(c, 2.5, dotPaint);
      canvas.drawCircle(
        c,
        7,
        Paint()
          ..color = accentColor.withValues(alpha: 0.2)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _CapsulePainter old) =>
      old.speedRatio != speedRatio || old.rpmRatio != rpmRatio;
}
