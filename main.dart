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
  SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  runApp(const CarismaApp());
}
class CarismaApp extends StatelessWidget {
  const CarismaApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        canvasColor: Colors.black,
        colorScheme: const ColorScheme.dark(surface: Colors.black, primary: Colors.cyanAccent),
      ),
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
  final AudioPlayer _player = AudioPlayer();
  List<File> _songs = [];
  int _songIdx = -1;
  bool _playing = false;

  BluetoothConnection? _obd;
  bool _obdOk = false, _connecting = false;
  String _obdStatus = "OBD Aranıyor";
  int _speed = 0, _rpm = 0, _temp = 0, _load = 0;
  double _stft = 0.0, _ltft = 0.0;
  String _volt = "0.0 V", _clock = "", _date = "";
  String _buf = "", _lastCmd = "", _dtcBuf = "";
  Timer? _pollTimer, _reconnTimer, _clockTimer;
  int _pollIdx = 0;
  int _pSpeed = 0, _pRpm = 0, _pTemp = 0, _pLoad = 0;
  double _pStft = 0.0, _pLtft = 0.0;
  String _pVolt = "0.0 V";
  List<String> _dtcs = [];
  bool _dtcReading = false;
    static const Map<String, String> carismaDtc = {
    "P0700": "Şanzıman kontrol modülü arızası",
    "P0300": "Rastgele silindir ateşleme hatası",
    "P0128": "Termostat arızası (soğutma suyu düşük)",
    "P0562": "Sistem voltajı düşük",
    "P0011": "VVT sistemi arızası",
    "P0133": "O2 sensörü yavaş yanıt",
    "P0420": "Katalizör verimliliği düşük",
  };
    int _teamIdx = 0;
  final List<Map<String, dynamic>> _teams = [
    {'name': 'Beşiktaş', 'asset': 'assets/bjk_logo.png', 'color': Colors.white},
    {'name': 'Galatasaray', 'asset': 'assets/gs_logi.png', 'color': Colors.amber},
    {'name': 'Fenerbahçe', 'asset': 'assets/fb_logo.png', 'color': Colors.yellowAccent},
    {'name': 'Trabzonspor', 'asset': 'assets/ts_logo.png', 'color': Colors.lightBlueAccent},
  ];
    @override
  void initState() {
    super.initState();
    _updateClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) => _updateClock());
    _startServices();
    _player.playerStateStream.listen((st) {
      if (mounted) setState(() => _playing = st.playing);
      if (st.processingState == ProcessingState.completed && _songs.isNotEmpty) {
        _playSong(_songIdx + 1);
      }
    });
  }
    void _updateClock() {
    final now = DateTime.now();
    const months = ["Ocak", "Şubat", "Mart", "Nisan", "Mayıs", "Haziran", "Temmuz", "Ağustos", "Eylül", "Ekim", "Kasım", "Aralık"];
    const days = ["Pazartesi", "Salı", "Çarşamba", "Perşembe", "Cuma", "Cumartesi", "Pazar"];
    final t = "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
    final d = "${now.day} ${months[now.month - 1]} ${days[now.weekday - 1]}";
    if (mounted && (t != _clock || d != _date)) setState(() { _clock = t; _date = d; });
  }

      Future<void> _startServices() async {
    try {
      await [Permission.audio, Permission.storage, Permission.bluetoothConnect, Permission.bluetoothScan].request();
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 400));
    try { await _loadSongs(); } catch (_) {}
    try { await _connectObd(); } catch (_) {}
    _reconnTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_obdOk && !_connecting) _connectObd();
    });
  }

  Future<void> _switchToBtMusic() async {
    try { await _player.pause(); } catch (_) {}
    final apps = await InstalledApps.getInstalledApps(true, false);
    for (final a in apps) {
      final n = a.name.toLowerCase(), p = a.packageName.toLowerCase();
      if (n.contains("bt music") || n.contains("bluetooth") || p.contains("btmusic") || p.contains("a2dp")) {
        await InstalledApps.startApp(a.packageName);
        return;
      }
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("BT Müzik uygulaması bulunamadı")));
    }
  }
    Future<void> _connectObd() async {
    if (_connecting) return;
    _connecting = true;
    try {
      await _obd?.close().catchError((_) {});
      final sp = await SharedPreferences.getInstance();
      String? mac = sp.getString('obd_mac_address');
      if (mac == null) {
        final list = await FlutterBluetoothSerial.instance.getBondedDevices();
        for (final dev in list) {
          if (RegExp(r'OBD|ELM|V-LINK', caseSensitive: false).hasMatch(dev.name ?? '')) {
            mac = dev.address;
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
      if (mounted) setState(() { _obdOk = true; _obdStatus = "OBD Bağlı"; });
      _obd!.input!.listen(_onData).onDone(() {
        if (mounted) setState(() { _obdOk = false; _obdStatus = "Koptu"; });
        _pollTimer?.cancel();
      });
            for (final c in ["ATZ", "ATE0", "ATL0", "ATSP0"]) {
        await _sendCmd(c);
        await Future.delayed(Duration(milliseconds: c == "ATZ" ? 1200 : 300));
      }
      await _sendCmd("0100");
      await Future.delayed(const Duration(milliseconds: 300));
            const cmds = ["010D", "010C", "0105", "0104", "0106", "0107", "ATRV"];
      _pollIdx = 0;
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(const Duration(milliseconds: 350), (_) async {
        if (!_obdOk) return;
        await _sendCmd(cmds[_pollIdx++ % cmds.length]);
        if (mounted) {
          setState(() {
            _speed = _pSpeed; _rpm = _pRpm; _temp = _pTemp;
            _load = _pLoad; _stft = _pStft; _ltft = _pLtft; _volt = _pVolt;
          });
        }
      });
    } catch (_) {
      if (mounted) setState(() { _obdOk = false; _obdStatus = "Bekleniyor"; });
    } finally {
      _connecting = false;
    }
    }
    Future<void> _sendCmd(String c) async {
    if (_obd != null && _obd!.isConnected) {
      _lastCmd = c;
      _obd!.output.add(Uint8List.fromList(utf8.encode("$c\r")));
      await _obd!.output.allSent;
    }
  }

  void _onData(Uint8List d) {
    _buf += utf8.decode(d, allowMalformed: true);
    if (_buf.contains('>')) {
      final clean = _buf.replaceAll(RegExp(r'[>\r\n]'), ' ').trim();
      _buf = "";
      if (_lastCmd == "03") {
        _dtcBuf += " $clean";
        if (_dtcBuf.contains("43")) { _parseDtc(_dtcBuf); _dtcBuf = ""; }
      } else {
        _parseObd(clean);
      }
    }
  }
    void _parseObd(String raw) {
    if (!mounted) return;
    if (_lastCmd == "04" && raw.contains("44")) { setState(() => _dtcs = []); return; }
    if (_lastCmd == "ATRV") {
      final match = RegExp(r'(\d+\.\d+)\s*V').firstMatch(raw);
      if (match != null) _pVolt = "${match.group(1)} V";
      return;
    }
    final bytes = raw.split(RegExp(r'\s+')).where((x) => x.length == 2).toList();
    int? readPid(String pid, [int off = 0]) {
      for (int i = 0; i < bytes.length - 1; i++) {
        if (bytes[i].toUpperCase() == "41" && bytes[i + 1].toUpperCase() == pid) {
          return (i + 2 + off < bytes.length) ? int.tryParse(bytes[i + 2 + off], radix: 16) : null;
        }
      }
      return null;
    }
    final s = readPid("0D"); if (s != null) _pSpeed = s;
    final r1 = readPid("0C", 0), r2 = readPid("0C", 1);
    if (r1 != null && r2 != null) _pRpm = ((r1 * 256) + r2) ~/ 4;
    final t = readPid("05"); if (t != null) _pTemp = t - 40;
    final l = readPid("04"); if (l != null) _pLoad = (l * 100) ~/ 255;
    final st = readPid("06"); if (st != null) _pStft = ((st - 128) * 100.0) / 128.0;
    final lt = readPid("07"); if (lt != null) _pLtft = ((lt - 128) * 100.0) / 128.0;
    }
    Future<void> _fetchFaults() async {
    if (!_obdOk) return;
    _dtcBuf = "";
    setState(() { _dtcReading = true; _dtcs = []; });
    await _sendCmd("03");
    await Future.delayed(const Duration(milliseconds: 900));
    if (mounted) setState(() => _dtcReading = false);
  }

  Future<void> _wipeFaults() async {
    if (!_obdOk) return;
    await _sendCmd("04");
    await Future.delayed(const Duration(milliseconds: 500));
    if (mounted) setState(() => _dtcs = []);
  }
    void _parseDtc(String txt) {
    final hex = txt.split(RegExp(r'\s+')).where((v) => v.length == 2).toList();
    final out = <String>[];
    int k = hex.indexWhere((e) => e.toUpperCase() == "43") + 1;
    while (k > 0 && k + 1 < hex.length) {
      final b1 = int.tryParse(hex[k], radix: 16) ?? 0;
      final b2 = int.tryParse(hex[k + 1], radix: 16) ?? 0;
      if (b1 == 0 && b2 == 0) break;
      out.add("${["P", "C", "B", "U"][b1 >> 6]}${(((b1 & 0x3F) << 4) | b2).toRadixString(16).toUpperCase().padLeft(3, '0')}");
      k += 2;
    }
    if (mounted) setState(() => _dtcs = out);
    }
    Future<void> _loadSongs() async {
    final Set<File> found = {};
    for (final dir in ['/storage/emulated/0/Music', '/storage/emulated/0/Download', '/storage/emulated/0']) {
      final d = Directory(dir);
      if (!await d.exists()) continue;
      await for (final item in d.list(recursive: dir != '/storage/emulated/0')) {
        if (item is File && RegExp(r'\.(mp3|m4a|wav|flac)$', caseSensitive: false).hasMatch(item.path)) found.add(item);
      }
    }
    if (mounted) setState(() => _songs = found.toList());
  }

  Future<void> _playSong(int idx) async {
    if (_songs.isEmpty) return;
    _songIdx = idx < 0 ? _songs.length - 1 : idx % _songs.length;
    setState(() {});
    await _player.setFilePath(_songs[_songIdx].path);
    await _player.play();
  }

    Widget _gauge(String val, String unit, String sub, bool left) {
    return CustomPaint(
      painter: _ArcPainter(left: left, ratio: left ? (_speed / 240).clamp(0.0, 1.0) : (_rpm / 8000).clamp(0.0, 1.0)),
      child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(val, style: const TextStyle(fontSize: 48, fontWeight: FontWeight.w900, color: Colors.white, height: 1.0)),
        Text(unit, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.redAccent)),
        const SizedBox(height: 8),
        Text(sub, style: const TextStyle(fontSize: 12, color: Colors.white70)),
      ])),
    );
    }
    Widget _centerHub() {
    return Column(children: [
      Text(_clock, style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w900, color: Colors.white, height: 1.0)),
      Text(_date, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.redAccent)),
      Expanded(child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Image.asset('assets/carisma.png', fit: BoxFit.contain, errorBuilder: (_, __, ___) => const Icon(Icons.directions_car, size: 110, color: Colors.redAccent)),
      )),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        const CircleAvatar(radius: 26, backgroundColor: Colors.black, backgroundImage: AssetImage('assets/tr_flag.png')),
        const SizedBox(width: 8),
        IconButton(icon: const Icon(Icons.navigation, color: Colors.redAccent), onPressed: () => InstalledApps.startApp("com.google.android.apps.maps")),
        IconButton(icon: const Icon(Icons.queue_music, color: Colors.white), onPressed: () => showModalBottomSheet(context: context, backgroundColor: Colors.black, builder: (_) => _musicSheet())),
                      IconButton(icon: const Icon(Icons.bluetooth_audio, color: Colors.cyanAccent), onPressed: _switchToBtMusic),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent.withValues(alpha: 0.2)),
          onPressed: () => showModalBottomSheet(context: context, backgroundColor: Colors.black, builder: (_) => _appsSheet()),
          child: const Text("MENÜ", style: TextStyle(color: Colors.white)),
        ),

                      const SizedBox(width: 8),
        GestureDetector(
          onTap: () => setState(() => _teamIdx = (_teamIdx + 1) % _teams.length),
          child: CircleAvatar(radius: 20, backgroundImage: AssetImage(_teams[_teamIdx]['asset'])),
        ),
      ]),
    ]);
    }
    @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(children: [
          Expanded(flex: 32, child: _gauge("$_speed", "KM/S", "Hararet: $_temp°C • Yük: %$_load", true)),
          Expanded(flex: 36, child: _centerHub()),
          Expanded(flex: 32, child: _gauge("$_rpm", "RPM", "$_volt • STFT ${_stft.toStringAsFixed(0)}%", false)),
        ]),
      ),
    );
  }
    Widget _musicSheet() => ListView.builder(
    itemCount: _songs.length,
    itemBuilder: (_, i) => ListTile(
      title: Text(_songs[i].path.split('/').last),
      onTap: () => _playSong(i),
    ),
  );
    Widget _appsSheet() => FutureBuilder(
    future: InstalledApps.getInstalledApps(true, false),
    builder: (_, s) => !s.hasData ? const Center(child: CircularProgressIndicator()) : ListView(
      children: s.data!.map((a) => ListTile(title: Text(a.name), onTap: () => InstalledApps.startApp(a.packageName))).toList(),
    ),
  );
}
class _ArcPainter extends CustomPainter {
  final bool left;
  final double ratio;
  _ArcPainter({required this.left, required this.ratio});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(8, 8, size.width - 16, size.height - 16);
    final bg = Paint()..color = Colors.white12..style = PaintingStyle.stroke..strokeWidth = 10..strokeCap = StrokeCap.round;
    final fg = Paint()..color = Colors.redAccent..style = PaintingStyle.stroke..strokeWidth = 10..strokeCap = StrokeCap.round;
    final start = left ? 2.3 : 0.84;
    final sweep = left ? 4.3 : -4.3;
    canvas.drawArc(rect, start, sweep, false, bg);
    canvas.drawArc(rect, start, sweep * ratio, false, fg);
  }

  @override
  bool shouldRepaint(covariant _ArcPainter old) => old.ratio != ratio;
}
