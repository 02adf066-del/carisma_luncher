import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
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
  bool _obdOk = false;
  String _obdStatus = "OBD Aranıyor";
  int _speed = 0, _rpm = 0, _temp = 0, _load = 0;
  double _stft = 0.0, _ltft = 0.0;
  String _volt = "0.0 V";
  String _clock = "";
  String _buf = "", _lastCmd = "", _dtcBuf = "";
  Timer? _pollTimer, _reconnTimer, _clockTimer;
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
    if (mounted) {
      setState(() => _clock = "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}");
    }
  }

  Future<void> _startServices() async {
    try {
      await [Permission.audio, Permission.storage, Permission.bluetoothConnect, Permission.bluetoothScan].request();
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 400));
    try { _loadSongs(); } catch (_) {}
    try { _connectObd(); } catch (_) {}
    _reconnTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_obdOk) _connectObd();
    });
  }
  Future<void> _connectObd() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      String? mac = prefs.getString('obd_mac_address');
      if (mac == null) {
        for (var d in await FlutterBluetoothSerial.instance.getBondedDevices()) {
          final n = (d.name ?? "").toUpperCase();
          if (n.contains("OBD") || n.contains("ELM") || n.contains("V-LINK")) {
            mac = d.address;
            await prefs.setString('obd_mac_address', mac);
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
      for (final c in ["ATZ", "ATE0", "ATSP0"]) {
        await _sendCmd(c);
        await Future.delayed(const Duration(milliseconds: 300));
      }
      int s = 0;
      const cmds = ["010D", "010C", "0105", "0104", "ATRV", "0106", "0107"];
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(const Duration(milliseconds: 350), (_) async {
        if (_obdOk) await _sendCmd(cmds[s++ % 7]);
      });
    } catch (_) {
      if (mounted) setState(() { _obdOk = false; _obdStatus = "Bekleniyor"; });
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
      _parseObd(clean);
    }
  }

  void _parseObd(String res) {
    if (!mounted) return;
    if (_lastCmd == "ATRV") {
      final m = RegExp(r'(\d+\.\d+)\s*V').firstMatch(res);
      if (m != null) setState(() => _volt = "${m.group(1)} V");
      return;
    }
    final p = res.split(RegExp(r'\s+')).where((e) => e.length == 2).toList();
    int? hex(String pid, [int off = 1]) {
      final i = p.indexOf(pid);
      return (i != -1 && i + off < p.length) ? int.tryParse(p[i + off], radix: 16) : null;
    }
    final spd = hex("0D");
    if (spd != null) setState(() => _speed = spd);
    final rA = hex("0C", 1), rB = hex("0C", 2);
    if (rA != null && rB != null) setState(() => _rpm = ((rA * 256) + rB) ~/ 4);
    final tmp = hex("05");
    if (tmp != null) setState(() => _temp = tmp - 40);
    final ld = hex("04");
    if (ld != null) setState(() => _load = (ld * 100) ~/ 255);
    final s1 = hex("06");
    if (s1 != null) setState(() => _stft = ((s1 - 128) * 100.0) / 128.0);
    final l1 = hex("07");
    if (l1 != null) setState(() => _ltft = ((l1 - 128) * 100.0) / 128.0);
    if (res.contains("43") || res.contains("47") || res.contains("NO DATA")) _dtcBuf = res;
  }

  Future<void> _loadSongs() async {
    final List<File> list = [];
    for (final p in ['/storage/emulated/0/Music', '/storage/emulated/0/Download', '/storage/emulated/0']) {
      final d = Directory(p);
      if (!await d.exists()) continue;
      await for (final f in d.list(recursive: p != '/storage/emulated/0')) {
        if (f is File && RegExp(r'\.(mp3|m4a|wav|flac)$', caseSensitive: false).hasMatch(f.path)) list.add(f);
      }
    }
    if (mounted) setState(() => _songs = list);
  }
  Future<void> _playSong(int i) async {
    if (_songs.isEmpty) return;
    _songIdx = i < 0 ? _songs.length - 1 : i % _songs.length;
    setState(() {});
    await _player.setFilePath(_songs[_songIdx].path);
    await _player.play();
  }

  Widget _buildLeftColumn() {
    return Column(children: [
      Expanded(flex: 4, child: _card(Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text("$_speed KM/S", style: const TextStyle(fontSize: 30, fontWeight: FontWeight.bold, color: Colors.cyanAccent)),
        IconButton(icon: const Icon(Icons.navigation, color: Colors.cyanAccent), onPressed: () => InstalledApps.startApp("com.google.android.apps.maps")),
      ]))),
      const SizedBox(height: 10),
      Expanded(flex: 5, child: _card(Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text("$_rpm RPM  •  $_volt", style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.white)),
        Text("Hararet: $_temp°C  •  Yük: %$_load", style: const TextStyle(color: Colors.cyanAccent, fontSize: 13)),
        Text("STFT: ${_stft.toStringAsFixed(1)}% | LTFT: ${_ltft.toStringAsFixed(1)}%", style: const TextStyle(color: Colors.white70, fontSize: 11)),
      ]))),
    ]);
  }
  Widget _buildCenterColumn() {
    return Stack(alignment: Alignment.center, children: [
      Positioned(top: 8, child: Text(_clock, style: const TextStyle(fontSize: 44, fontWeight: FontWeight.w900, color: Colors.cyanAccent))),
      Padding(padding: const EdgeInsets.only(top: 66, bottom: 60), child: Image.asset('assets/carisma.png', fit: BoxFit.contain)),
      Positioned(bottom: 4, child: Row(children: [
        CircleAvatar(radius: 28, backgroundColor: Colors.black, backgroundImage: const AssetImage('assets/tr_flag.png')),
        const SizedBox(width: 12),
        ElevatedButton.icon(onPressed: () => showModalBottomSheet(context: context, builder: (_) => _appsSheet()), icon: const Icon(Icons.apps), label: const Text("MENÜ")),
        const SizedBox(width: 12),
        GestureDetector(onTap: () => setState(() => _teamIdx = (_teamIdx + 1) % _teams.length), child: CircleAvatar(radius: 22, backgroundImage: AssetImage(_teams[_teamIdx]['asset']))),
      ])),
    ]);
  }
  Widget _buildRightColumn() {
    return _card(Column(children: [
      Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        IconButton(icon: const Icon(Icons.skip_previous), onPressed: () => _playSong(_songIdx - 1)),
        IconButton(icon: Icon(_playing ? Icons.pause : Icons.play_arrow, color: Colors.cyanAccent), onPressed: () => _playing ? _player.pause() : _player.play()),
        IconButton(icon: const Icon(Icons.skip_next), onPressed: () => _playSong(_songIdx + 1)),
      ]),
      Expanded(child: ListView.builder(itemCount: _songs.length, itemBuilder: (_, i) => ListTile(
        dense: true,
        title: Text(_songs[i].path.split('/').last, maxLines: 1, style: TextStyle(color: i == _songIdx ? Colors.cyanAccent : Colors.white)),
        onTap: () => _playSong(i),
      ))),
    ]));
  }
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(children: [
          Expanded(flex: 28, child: _buildLeftColumn()),
          Expanded(flex: 42, child: _buildCenterColumn()),
          Expanded(flex: 30, child: _buildRightColumn()),
        ]),
      ),
    );
  }
  Widget _card(Widget child) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Colors.black,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.3)),
    ),
    child: child,
  );
  Widget _appsSheet() {
    return SizedBox(
      height: 360,
      child: FutureBuilder(
        future: InstalledApps.getInstalledApps(true, true),
        builder: (_, s) => !s.hasData ? const Center(child: CircularProgressIndicator()) : GridView.count(
          crossAxisCount: 6,
          children: s.data!.map((a) => InkWell(
            onTap: () => InstalledApps.startApp(a.packageName),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (a.icon != null) Image.memory(a.icon!, width: 40, height: 40),
              Text(a.name, maxLines: 1, style: const TextStyle(fontSize: 11)),
            ]),
          )).toList(),
        ),
      ),
    );
  }
}
