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
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        canvasColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          surface: Colors.black,
          primary: Colors.cyanAccent,
        ),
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
  bool _connecting = false;
  String _obdStatus = "OBD Aranıyor";
  int _speed = 0, _rpm = 0, _temp = 0, _load = 0;
  double _stft = 0.0, _ltft = 0.0;
  String _volt = "0.0 V";
  String _clock = "";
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
    {'name': 'Beşiktaş', 'asset': 'bjk_logo.png', 'color': Colors.white},
    {'name': 'Galatasaray', 'asset': 'gs_logi.png', 'color': Colors.amber},
    {'name': 'Fenerbahçe', 'asset': 'fb_logo.png', 'color': Colors.yellowAccent},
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

  @override
  void dispose() {
    _pollTimer?.cancel();
    _reconnTimer?.cancel();
    _clockTimer?.cancel();
    _obd?.close().catchError((_) {});
    _player.dispose().catchError((_) {});
    super.dispose();
  }

  void _updateClock() {
    final now = DateTime.now();
    final t = "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
    if (mounted && t != _clock) setState(() => _clock = t);
  }

  Future<void> _startServices() async {
    try {
      final perms = <Permission>[
        Permission.bluetoothConnect,
        Permission.bluetoothScan,
      ];
      if (Platform.isAndroid) {
        final sdk = (await _getAndroidSdk()) ?? 33;
        if (sdk >= 33) {
          perms.add(Permission.audio);
        } else {
          perms.add(Permission.storage);
        }
      }
      await perms.request();
    } catch (_) {}

    await Future.delayed(const Duration(milliseconds: 400));
    try { await _loadSongs(); } catch (_) {}
    try { await _connectObd(); } catch (_) {}
    _reconnTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_obdOk && !_connecting) _connectObd();
    });
  }

  Future<int?> _getAndroidSdk() async {
    try {
      final v = await const MethodChannel('carisma/sdk').invokeMethod<int>('getSdk');
      return v;
    } catch (_) {
      return null;
    }
  }

  Future<void> _connectObd() async {
    if (_connecting) return;
    _connecting = true;
    try {
      try { await _obd?.close(); } catch (_) {}
      _obd = null;
      _obdOk = false;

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

      for (final c in ["ATZ", "ATE0", "ATL0", "ATSP0"]) {
        await _sendCmd(c);
        await Future.delayed(c == "ATZ"
            ? const Duration(milliseconds: 1200)
            : const Duration(milliseconds: 300));
      }

      await _sendCmd("0100");
      await Future.delayed(const Duration(milliseconds: 300));

      const cmds = ["010D", "010C", "0105", "0104", "0106", "0107", "ATRV"];
      _pollIdx = 0;
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(const Duration(milliseconds: 350), (_) async {
        if (!_obdOk) return;
        final c = cmds[_pollIdx++ % cmds.length];
        await _sendCmd(c);
        if (c == "ATRV") {
          await Future.delayed(const Duration(milliseconds: 100));
        }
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
        _dtcBuf += " " + clean;
        if (_dtcBuf.contains("43")) {
          _parseDtc(_dtcBuf);
          _dtcBuf = "";
        }
      } else {
        _parseObd(clean);
      }
    }
  }

  void _parseObd(String res) {
    if (!mounted) return;

    if (_lastCmd == "04") {
      if (res.contains("44")) {
        setState(() => _dtcs = []);
      }
      return;
    }

    if (_lastCmd == "ATRV") {
      final m = RegExp(r'(\d+\.\d+)\s*V').firstMatch(res);
      if (m != null) _pVolt = "${m.group(1)} V";
      return;
    }

    final p = res.split(RegExp(r'\s+')).where((e) => e.length == 2).toList();

    int? hex(String pid, [int dataOffset = 0]) {
      for (int i = 0; i < p.length - 1; i++) {
        if (p[i].toUpperCase() == "41" && p[i + 1].toUpperCase() == pid) {
          final idx = i + 2 + dataOffset;
          if (idx < p.length) return int.tryParse(p[idx], radix: 16);
        }
      }
      return null;
    }

    final spd = hex("0D");
    if (spd != null) _pSpeed = spd;

    final rA = hex("0C", 0), rB = hex("0C", 1);
    if (rA != null && rB != null) _pRpm = ((rA * 256) + rB) ~/ 4;

    final tmp = hex("05");
    if (tmp != null) _pTemp = tmp - 40;

    final ld = hex("04");
    if (ld != null) _pLoad = (ld * 100) ~/ 255;

    final s1 = hex("06");
    if (s1 != null) _pStft = ((s1 - 128) * 100.0) / 128.0;

    final l1 = hex("07");
    if (l1 != null) _pLtft = ((l1 - 128) * 100.0) / 128.0;
  }

  Future<void> _readDtc() async {
    if (!_obdOk) return;
    _dtcBuf = "";
    setState(() { _dtcReading = true; _dtcs = []; });
    await _sendCmd("03");
    await Future.delayed(const Duration(milliseconds: 900));
    if (mounted) setState(() => _dtcReading = false);
  }

  Future<void> _clearDtc() async {
    if (!_obdOk) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: Colors.black,
        title: const Text("Arıza kodlarını sil?"),
        content: const Text("Bu işlem geri alınamaz."),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text("İptal")),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text("Sil", style: TextStyle(color: Colors.red))),
        ],
      ),
    );
    if (ok != true) return;
    await _sendCmd("04");
    await Future.delayed(const Duration(milliseconds: 600));
    if (mounted) setState(() => _dtcs = []);
  }

  void _parseDtc(String raw) {
    final bytes = raw.split(RegExp(r'\s+')).where((e) => e.length == 2).toList();
    final codes = <String>[];
    int i = 0;
    while (i < bytes.length && bytes[i].toUpperCase() != "43") i++;
    i++;
    while (i + 1 < bytes.length) {
      final a = int.tryParse(bytes[i], radix: 16) ?? 0;
      final b = int.tryParse(bytes[i + 1], radix: 16) ?? 0;
      if (a == 0 && b == 0) break;
      final prefix = ["P", "C", "B", "U"][a >> 6];
      final code = "$prefix${(((a & 0x3F) << 4) | b).toRadixString(16).toUpperCase().padLeft(3, '0')}";
      codes.add(code);
      i += 2;
    }
    if (mounted) setState(() => _dtcs = codes);
  }

  Future<void> _loadSongs() async {
    final Set<File> set = {};
    for (final p in ['/storage/emulated/0/Music', '/storage/emulated/0/Download']) {
      final d = Directory(p);
      if (!await d.exists()) continue;
      await for (final f in d.list(recursive: true)) {
        if (f is File &&
            RegExp(r'\.(mp3|m4a|wav|flac)$', caseSensitive: false).hasMatch(f.path)) {
          set.add(f);
        }
      }
    }
    final root = Directory('/storage/emulated/0');
    if (await root.exists()) {
      await for (final f in root.list(recursive: false)) {
        if (f is File &&
            RegExp(r'\.(mp3|m4a|wav|flac)$', caseSensitive: false).hasMatch(f.path)) {
          set.add(f);
        }
      }
    }
    if (mounted) setState(() => _songs = set.toList());
  }

  Future<void> _playSong(int i) async {
    if (_songs.isEmpty) return;
    final newIdx = i < 0 ? _songs.length - 1 : i % _songs.length;
    if (newIdx == _songIdx && _player.playing) return;
    _songIdx = newIdx;
    setState(() {});
    try {
      await _player.setFilePath(_songs[_songIdx].path);
      await _player.play();
    } catch (e) {
      debugPrint("Çalma hatası: $e");
      if (mounted) setState(() => _playing = false);
    }
  }

  Widget _buildLeftColumn() {
    return Column(children: [
      Expanded(
        flex: 4,
        child: _card(Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text("$_speed KM/S",
                style: const TextStyle(
                    fontSize: 30,
                    fontWeight: FontWeight.bold,
                    color: Colors.cyanAccent)),
            IconButton(
                icon: const Icon(Icons.navigation, color: Colors.cyanAccent),
                onPressed: () => _launchApp("com.google.android.apps.maps")),
          ],
        )),
      ),
      const SizedBox(height: 10),
      Expanded(
        flex: 5,
        child: _card(Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text("$_rpm RPM  •  $_volt",
                style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: Colors.white)),
            Text("Hararet: $_temp°C  •  Yük: %$_load",
                style: const TextStyle(color: Colors.cyanAccent, fontSize: 13)),
            Text(
                "STFT: ${_stft.toStringAsFixed(1)}% | LTFT: ${_ltft.toStringAsFixed(1)}%",
                style: const TextStyle(color: Colors.white70, fontSize: 11)),
            const Spacer(),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.amber.withValues(alpha: 0.15),
                  foregroundColor: Colors.amber,
                ),
                onPressed: () => showModalBottomSheet(
                  context: context,
                  backgroundColor: Colors.black,
                  isScrollControlled: true,
                  builder: (_) => DtcSheet(
                    onRead: _readDtc,
                    onClear: _clearDtc,
                    dtcs: _dtcs,
                    reading: _dtcReading,
                    descriptions: carismaDtc,
                  ),
                ),
                icon: const Icon(Icons.warning_amber),
                label: const Text("ARIZA KODLARI"),
              ),
            ),
          ],
        )),
      ),
    ]);
  }

  Widget _buildCenterColumn() {
    return Stack(alignment: Alignment.center, children: [
      Positioned(
          top: 8,
          child: Text(_clock,
              style: const TextStyle(
                  fontSize: 44,
                  fontWeight: FontWeight.w900,
                  color: Colors.cyanAccent))),
      Padding(
        padding: const EdgeInsets.only(top: 66, bottom: 60),
        child: Image.asset('carisma.png',
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Icon(Icons.directions_car,
                size: 120, color: Colors.cyanAccent)),
      ),
      Positioned(
        bottom: 4,
        child: Row(children: [
          const CircleAvatar(
              radius: 28,
              backgroundColor: Colors.black,
              backgroundImage: AssetImage('assets/tr_flag.png')),
          const SizedBox(width: 12),
          ElevatedButton.icon(
              onPressed: () => showModalBottomSheet(
                  context: context, builder: (_) => _appsSheet()),
              icon: const Icon(Icons.apps),
              label: const Text("MENÜ")),
          const SizedBox(width: 12),
          GestureDetector(
              onTap: () =>
                  setState(() => _teamIdx = (_teamIdx + 1) % _teams.length),
              child: CircleAvatar(
                  radius: 22,
                  backgroundImage: AssetImage(_teams[_teamIdx]['asset']))),
        ]),
      ),
    ]);
  }

  Widget _buildRightColumn() {
    return _card(Column(children: [
      Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        IconButton(
            icon: const Icon(Icons.skip_previous),
            onPressed: () => _playSong(_songIdx - 1)),
        IconButton(
            icon: Icon(_playing ? Icons.pause : Icons.play_arrow,
                color: Colors.cyanAccent),
            onPressed: () => _playing ? _player.pause() : _player.play()),
        IconButton(
            icon: const Icon(Icons.skip_next),
            onPressed: () => _playSong(_songIdx + 1)),
      ]),
      Expanded(
        child: ListView.builder(
          itemCount: _songs.length,
          itemBuilder: (_, i) => ListTile(
            dense: true,
            title: Text(_songs[i].path.split('/').last,
                maxLines: 1,
                style: TextStyle(
                    color: i == _songIdx ? Colors.cyanAccent : Colors.white)),
            onTap: () => _playSong(i),
          ),
        ),
      ),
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

  Future<void> _launchApp(String pkg) async {
    try {
      await InstalledApps.startApp(pkg);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Uygulama bulunamadı")),
        );
      }
    }
  }

  Widget _appsSheet() {
    return SizedBox(
      height: 360,
      child: FutureBuilder(
        future: InstalledApps.getInstalledApps(true, true),
        builder: (_, s) => !s.hasData
            ? const Center(child: CircularProgressIndicator())
            : GridView.count(
                crossAxisCount: 6,
                children: s.data!.map((a) => InkWell(
                      onTap: () => _launchApp(a.packageName),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (a.icon != null)
                            Image.memory(a.icon!, width: 40, height: 40),
                          Text(a.name,
                              maxLines: 1,
                              style: const TextStyle(fontSize: 11)),
                        ],
                      ),
                    )).toList(),
              ),
      ),
    );
  }
}

class DtcSheet extends StatefulWidget {
  final Future<void> Function() onRead;
  final Future<void> Function() onClear;
  final List<String> dtcs;
  final bool reading;
  final Map<String, String> descriptions;

  const DtcSheet({
    super.key,
    required this.onRead,
    required this.onClear,
    required this.dtcs,
    required this.reading,
    required this.descriptions,
  });

  @override
  State<DtcSheet> createState() => _DtcSheetState();
}

class _DtcSheetState extends State<DtcSheet> {
  late List<String> _localDtcs;
  late bool _localReading;

  @override
  void initState() {
    super.initState();
    _localDtcs = List.from(widget.dtcs);
    _localReading = widget.reading;
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 400,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text("Arıza Kodları",
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              Row(children: [
                IconButton(
                  icon: const Icon(Icons.refresh, color: Colors
