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

class _CarDashboardScreenState extends State<CarDashboardScreen> {
  final AudioPlayer _audio = AudioPlayer();
  StreamSubscription<PlayerState>? _audioSub;
  List<File> _tracks = [];
  int _trackIndex = -1;
  bool _isPlaying = false;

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
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _reconnTimer?.cancel();
    _clockTimer?.cancel();
    _audioSub?.cancel();
    _obdSub?.cancel();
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
    Colors.cyanAccent,
    Colors.white,
    Colors.redAccent,
    Colors.lightGreenAccent,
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
            style: TextStyle(color: Colors.cyanAccent)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: ctrl,
            style: const TextStyle(color: Colors.white),
            decoration:
                const InputDecoration(hintText: "Örn: MITSUBISHI CARISMA"),
          ),
          const SizedBox(height: 12),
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
                const Text("Kaydet", style: TextStyle(color: Colors.cyanAccent)),
          ),
        ],
      ),
    ),
  );
}

Widget _sideGauge({
  required String val,
  required String unit,
  required String sub,
  required double ratio,
  required bool isLeft,
}) {
  return Column(children: [
    Expanded(
      child: CustomPaint(
        painter: _DepthWingPainter(left: isLeft, ratio: ratio),
        child: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(val,
                style: const TextStyle(
                    fontSize: 44,
                    fontWeight: FontWeight.w900,
                    color: Colors.white,
                    height: 1.0)),
            Text(unit,
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: Colors.redAccent)),
            const SizedBox(height: 6),
            Text(sub,
                style:
                    const TextStyle(fontSize: 11, color: Colors.white70)),
          ]),
        ),
      ),
    ),
    SizedBox(
      height: 62,
      child: isLeft
          ? const CircleAvatar(
              radius: 28,
              backgroundColor: Colors.black,
              backgroundImage: AssetImage('assets/tr_flag.png'),
            )
          : GestureDetector(
              onTap: () async {
                setState(() => _teamIdx = (_teamIdx + 1) % _teams.length);
                (await SharedPreferences.getInstance())
                    .setInt('team_idx', _teamIdx);
              },
              child: CircleAvatar(
                radius: 28,
                backgroundColor: Colors.black,
                backgroundImage: AssetImage(_teams[_teamIdx]['asset']),
              ),
            ),
    ),
  ]);
}
  
  Widget _centerConsole() {
    final songName = (_trackIndex >= 0 && _trackIndex < _tracks.length)
        ? _tracks[_trackIndex]
            .path
            .split('/')
            .last
            .replaceAll(RegExp(r'\.(mp3|m4a|wav|flac)$', caseSensitive: false), '')
        : "Müzik Seçilmedi";
    return Column(children: [
      Text(_clock,
          style: const TextStyle(
              fontSize: 40,
              fontWeight: FontWeight.w900,
              color: Colors.white,
              height: 1.0)),
      Text(_date,
          style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: Colors.redAccent)),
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
          child: Image.asset(
            'assets/carisma.png',
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Icon(Icons.directions_car,
                size: 90, color: Colors.cyanAccent),
          ),
        ),
      ),
      GestureDetector(
        onTap: _showSongsModal,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          decoration: BoxDecoration(
              color: Colors.white10, borderRadius: BorderRadius.circular(12)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.music_note, size: 14, color: Colors.cyanAccent),
            const SizedBox(width: 6),
            Flexible(
              child: Text(songName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12,
                      color: Colors.white,
                      fontWeight: FontWeight.w500)),
            ),
          ]),
        ),
      ),
      const SizedBox(height: 4),
      Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.navigation, color: Colors.cyanAccent),
            onPressed: () =>
                InstalledApps.startApp("com.google.android.apps.maps")),
        IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(_isPlaying ? Icons.pause : Icons.play_arrow,
                color: Colors.white),
            onPressed: () => _isPlaying
                ? _audio.pause()
                : (_trackIndex < 0 ? _playTrack(0) : _audio.play())),
        IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.queue_music, color: Colors.white),
            onPressed: _showSongsModal),
        IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.bluetooth_audio,
                color: Colors.lightBlueAccent),
            onPressed: _openBtAudio),
        IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.build_circle,
                color: _dtcs.isEmpty ? Colors.white54 : Colors.redAccent),
            onPressed: _showDtcModal),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF3E1F1F),
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            minimumSize: const Size(0, 32),
          ),
          onPressed: _showAppsModal,
          child: const Text("MENÜ"),
        ),
      ]),
    ]);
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
                  color: idx == _trackIndex ? Colors.cyanAccent : Colors.white)),
          trailing: idx == _trackIndex
              ? const Icon(Icons.volume_up, color: Colors.cyanAccent)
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
                      color: Colors.cyanAccent,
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
      body: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(children: [
          Expanded(
            flex: 30,
            child: _sideGauge(
              val: "$_speed",
              unit: "KM/S",
              sub: "Hararet: $_temp°C • Yük: %$_load",
              ratio: (_speed / 240).clamp(0.0, 1.0),
              isLeft: true,
            ),
          ),
          Expanded(flex: 40, child: _centerConsole()),
          Expanded(
            flex: 30,
            child: _sideGauge(
              val: "$_rpm",
              unit: "RPM",
              sub: "$_volt • STFT ${_stft.toStringAsFixed(0)}%",
              ratio: (_rpm / 8000).clamp(0.0, 1.0),
              isLeft: false,
            ),
          ),
        ]),
      ),
    );
  }
}

class _DepthWingPainter extends CustomPainter {
  final bool left;
  final double ratio;

  _DepthWingPainter({required this.left, required this.ratio});

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(
        left ? size.width * 0.62 : size.width * 0.38, size.height * 0.5);
    final r = math.min(size.width * 0.56, size.height * 0.44);
    final rect = Rect.fromCircle(center: c, radius: r);
    final start = left ? 2.15 : 0.99;
    final sweep = left ? 4.4 : -4.4;
    final activeColor = Color.lerp(Colors.cyanAccent, Colors.redAccent, ratio)!;

    canvas.drawArc(
      rect.inflate(10),
      start,
      sweep,
      false,
      Paint()
        ..color = activeColor.withValues(alpha: 0.14)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 22
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12),
    );
    canvas.drawArc(
      rect,
      start,
      sweep,
      false,
      Paint()
        ..color = Colors.white12
        ..style = PaintingStyle.stroke
        ..strokeWidth = 10
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawArc(
      rect,
      start,
      sweep * ratio,
      false,
      Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 10
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _DepthWingPainter old) => old.ratio != ratio;
}
