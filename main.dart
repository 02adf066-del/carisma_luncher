import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_3d_controller/flutter_3d_controller.dart';
import 'package:flutter_bluetooth_serial_plus/flutter_bluetooth_serial_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:just_audio/just_audio.dart';
import 'package:on_audio_query_pluse/on_audio_query.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:installed_apps/installed_apps.dart';
import 'package:installed_apps/app_info.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const CarismaLauncherApp());
}

class CarismaLauncherApp extends StatelessWidget {
  const CarismaLauncherApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        canvasColor: Colors.black,
        dialogBackgroundColor: Colors.black,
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
    final AudioPlayer _audioPlayer = AudioPlayer();
  List<File> _songs = [];
  int _currentIndex = -1;
  bool _isPlaying = false;
  double _stft = 0.0;
  double _ltft = 0.0;
  String _rawDtcBuffer = "";
late final WebViewController _car3dController;
  

  BluetoothConnection? _obdConnection;
  bool _obdConnected = false;
  String _obdStatus = "OBD Aranıyor...";
  int _speedKmh = 0;
  int _rpm = 0;
  int _coolantTemp = 0;
  int _engineLoad = 0;
  String _voltage = "0.0 V";
  bool _showBigHud = false;

  Timer? _obdPollingTimer;
  Timer? _reconnectTimer;
  String _buffer = "";
  String _lastCommand = "";
  
  int _teamIndex = 0;
  final List<Map<String, dynamic>> _teams = [
    {'name': 'Beşiktaş', 'asset': 'assets/bjk_logo.png', 'color': Colors.white},
    {'name': 'Galatasaray', 'asset': 'assets/gs_logi.png', 'color': Colors.amber},
    {'name': 'Fenerbahçe', 'asset': 'assets/fb_logo.png', 'color': Colors.yellowAccent},
    {'name': 'Trabzonspor', 'asset': 'assets/ts_logo.png', 'color': Colors.lightBlueAccent},
  ];

  void _showTeamSelector() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF14181F),
        title: const Text('Takım Seç', style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(_teams.length, (i) {
            return ListTile(
              leading: Image.asset(_teams[i]['asset'], width: 32, height: 32),
              title: Text(_teams[i]['name'], style: const TextStyle(color: Colors.white)),
              trailing: _teamIndex == i
                  ? const Icon(Icons.check_circle, color: Colors.cyanAccent)
                  : null,
              onTap: () {
                setState(() => _teamIndex = i);
                Navigator.pop(ctx);
              },
            );
          }),
        ),
      ),
    );
  }
  void initState() {
    super.initState();
    _initPermissionsAndStart();
    _audioPlayer.playerStateStream.listen((state) {
      if (mounted) setState(() => _isPlaying = state.playing);
    });
  }
  Future<void> _initPermissionsAndStart() async {
    try {
      await Permission.audio.request();
      await Permission.storage.request();
      await Permission.bluetoothConnect.request();
      await Permission.bluetoothScan.request();
    } catch (e) {}

    await Future.delayed(const Duration(milliseconds: 500));
    try { _loadSongs(); } catch (e) {}
        _car3dController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.transparent)
      ..loadFlutterAsset('assets/carisma_3d.html');
    
    try { _autoConnectObd(); } catch (e) {}

    _reconnectTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_obdConnected) _autoConnectObd();
    });
  }
  

  Future<void> _autoConnectObd() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      String? savedAddress = prefs.getString('obd_mac_address');

      if (savedAddress == null) {
        List<BluetoothDevice> bonded = await FlutterBluetoothSerial.instance.getBondedDevices();
        for (var device in bonded) {
          final name = (device.name ?? "").toUpperCase();
          if (name.contains("OBD") || name.contains("ELM") || name.contains("V-LINK")) {
            savedAddress = device.address;
            await prefs.setString('obd_mac_address', savedAddress);
            break;
          }
        }
      }

      if (savedAddress == null) {
        if (mounted) setState(() => _obdStatus = "Cihaz Seç (Dokun)");
        return;
      }

      if (mounted) setState(() => _obdStatus = "Bağlanıyor...");
      _obdConnection = await BluetoothConnection.toAddress(savedAddress);

      if (mounted) {
        setState(() {
          _obdConnected = true;
          _obdStatus = "OBD Bağlı";
        });
      }

      _obdConnection!.input!.listen(_onObdDataReceived).onDone(() {
        if (mounted) {
          setState(() {
            _obdConnected = false;
            _obdStatus = "Bağlantı Koptu";
          });
        }
        _obdPollingTimer?.cancel();
      });

      await _sendObdCommand("ATZ");
      await Future.delayed(const Duration(milliseconds: 600));
      await _sendObdCommand("ATE0");
      await Future.delayed(const Duration(milliseconds: 200));
      await _sendObdCommand("ATSP0");
      await Future.delayed(const Duration(milliseconds: 300));

      int step = 0;
      _obdPollingTimer?.cancel();
      _obdPollingTimer = Timer.periodic(const Duration(milliseconds: 350), (_) async {
        if (!_obdConnected) return;
        switch (step) {
          case 0:
            await _sendObdCommand("010D");
            break;
          case 1:
            await _sendObdCommand("010C");
            break;
          case 2:
            await _sendObdCommand("0105");
            break;
          case 3:
            await _sendObdCommand("0104");
            break;
          case 4:
            await _sendObdCommand("ATRV");
            break;
          case 5:
            await _sendObdCommand("0106");
            break;
          case 6:
            await _sendObdCommand("0107");
            break;
   }
   step = (step + 1) % 7;
        
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _obdConnected = false;
          _obdStatus = "OBD Bekleniyor";
        });
      }
    }
  }

  Future<void> _sendObdCommand(String cmd) async {
    if (_obdConnection != null && _obdConnection!.isConnected) {
      _lastCommand = cmd;
      _obdConnection!.output.add(Uint8List.fromList(utf8.encode("$cmd\r")));
      await _obdConnection!.output.allSent;
    }
  }

  void _onObdDataReceived(Uint8List data) {
    _buffer += utf8.decode(data, allowMalformed: true);
    if (_buffer.contains('>')) {
      final clean = _buffer.replaceAll('>', '').replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
      _buffer = "";
      _parseObdResponse(clean);
    }
  }

  void _parseObdResponse(String response) {
    if (!mounted) return;

    if (_lastCommand == "ATRV" && response.contains("V")) {
      setState(() => _voltage = response);
      return;
    }

    final parts = response.split(RegExp(r'\s+')).where((e) => e.length == 2).toList();

    int idxSpeed = parts.indexOf("0D");
    if (idxSpeed != -1 && idxSpeed + 1 < parts.length) {
      final val = int.tryParse(parts[idxSpeed + 1], radix: 16);
      if (val != null) setState(() => _speedKmh = val);
    }

    int idxRpm = parts.indexOf("0C");
    if (idxRpm != -1 && idxRpm + 2 < parts.length) {
      final a = int.tryParse(parts[idxRpm + 1], radix: 16);
      final b = int.tryParse(parts[idxRpm + 2], radix: 16);
      if (a != null && b != null) setState(() => _rpm = ((a * 256) + b) ~/ 4);
    }

    int idxTemp = parts.indexOf("05");
    if (idxTemp != -1 && idxTemp + 1 < parts.length) {
      final val = int.tryParse(parts[idxTemp + 1], radix: 16);
      if (val != null) setState(() => _coolantTemp = val - 40);
    }

    int idxLoad = parts.indexOf("04");
    if (idxLoad != -1 && idxLoad + 1 < parts.length) {
      final val = int.tryParse(parts[idxLoad + 1], radix: 16);
      if (val != null) setState(() => _engineLoad = (val * 100) ~/ 255);
    }
    if (response.contains("43") || response.contains("47") || response.contains("NO DATA")) {
      _rawDtcBuffer = response;
    }

    int idxStft = parts.indexOf("06");
    if (idxStft != -1 && idxStft + 1 < parts.length) {
      final val = int.tryParse(parts[idxStft + 1], radix: 16);
      if (val != null) setState(() => _stft = ((val - 128) * 100.0) / 128.0);
    }

    int idxLtft = parts.indexOf("07");
    if (idxLtft != -1 && idxLtft + 1 < parts.length) {
      final val = int.tryParse(parts[idxLtft + 1], radix: 16);
      if (val != null) setState(() => _ltft = ((val - 128) * 100.0) / 128.0);
    }
  }

  Future<void> _selectObdDeviceDialog() async {
    List<BluetoothDevice> bonded = await FlutterBluetoothSerial.instance.getBondedDevices();
    if (!mounted) return;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.black,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Colors.cyanAccent, width: 1),
        ),
        title: const Text("OBD2 Cihazını Seçin"),
        content: SizedBox(
          width: 300,
          height: 220,
          child: bonded.isEmpty
              ? const Center(child: Text("Eşleşmiş Bluetooth cihazı yok.\nÖnce Android ayarlarından OBDII'yi eşleştirin."))
              : ListView.builder(
                  itemCount: bonded.length,
                  itemBuilder: (_, i) => ListTile(
                    leading: const Icon(Icons.bluetooth, color: Colors.cyanAccent),
                    title: Text(bonded[i].name ?? "Bilinmeyen Cihaz"),
                    subtitle: Text(bonded[i].address, style: const TextStyle(fontSize: 11)),
                    onTap: () async {
                      final prefs = await SharedPreferences.getInstance();
                      await prefs.setString('obd_mac_address', bonded[i].address);
                      if (ctx.mounted) Navigator.pop(ctx);
                      _obdConnection?.dispose();
                      _autoConnectObd();
                    },
                  ),
                ),
        ),
      ),
    );
  }
    List<String> _decodeDtcs(String raw, String modeHeader) {
    final cleaned = raw.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '').toUpperCase();
    final List<String> codes = [];
    int idx = cleaned.indexOf(modeHeader);
    if (idx == -1) return codes;
    String data = cleaned.substring(idx + 2);
    const prefixes = ['P0', 'P1', 'P2', 'P3', 'C0', 'C1', 'C2', 'C3', 'B0', 'B1', 'B2', 'B3', 'U0', 'U1', 'U2', 'U3'];
    for (int i = 0; i + 4 <= data.length; i += 4) {
      final chunk = data.substring(i, i + 4);
      if (chunk == "0000") continue;
      final firstNibble = int.tryParse(chunk[0], radix: 16);
      if (firstNibble != null && firstNibble < prefixes.length) {
        final code = "${prefixes[firstNibble]}${chunk.substring(1)}";
        if (!codes.contains(code)) codes.add(code);
      }
    }
    return codes;
  }

  Future<void> _showDtcDialog() async {
    String dtcResult = "STFT: ${_stft.toStringAsFixed(1)}%  |  LTFT: ${_ltft.toStringAsFixed(1)}%\n\nECU arıza kodlarını okumak için 'Kodu Oku' butonuna basın.";
    if (!_obdConnected || _obdConnection == null) {
      dtcResult = "OBD2 cihazı bağlı değil!";
    }
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          backgroundColor: const Color(0xFF14181F),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Colors.cyanAccent),
          ),
          title: const Text("ECU Arıza Kodu (P0xxx / P1xxx) & Yakıt", style: TextStyle(color: Colors.white, fontSize: 15)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(dtcResult, style: const TextStyle(color: Colors.cyanAccent, fontSize: 13)),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.cyanAccent),
                    onPressed: () async {
                      if (_obdConnection != null && _obdConnected) {
                        setDlgState(() => dtcResult = "Kayıtlı ve bekleyen ECU kodları taranıyor...");
                        _rawDtcBuffer = "";
                        await _sendObdCommand("03");
                        await Future.delayed(const Duration(milliseconds: 900));
                        final stored = _decodeDtcs(_rawDtcBuffer, "43");

                        _rawDtcBuffer = "";
                        await _sendObdCommand("07");
                        await Future.delayed(const Duration(milliseconds: 900));
                        final pending = _decodeDtcs(_rawDtcBuffer, "47");

                        final allCodes = {...stored, ...pending}.toList();
                        setDlgState(() {
                          if (allCodes.isEmpty) {
                            dtcResult = "STFT: ${_stft.toStringAsFixed(1)}%  |  LTFT: ${_ltft.toStringAsFixed(1)}%\n\nTemiz: Kayıtlı veya bekleyen arıza kodu bulunamadı.";
                          } else {
                            dtcResult = "STFT: ${_stft.toStringAsFixed(1)}%  |  LTFT: ${_ltft.toStringAsFixed(1)}%\n\nBulunan Arıza Kodları:\n• ${allCodes.join('\n• ')}";
                          }
                        });
                      } else {
                        setDlgState(() => dtcResult = "Önce OBD2 cihazını bağlayın.");
                      }
                    },
                    child: const Text("Kodu Oku", style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold)),
                  ),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
                    onPressed: () async {
                      if (_obdConnection != null && _obdConnected) {
                        await _sendObdCommand("04");
                        setDlgState(() => dtcResult = "Arıza kodları silme komutu (04) ECU'ya gönderildi!");
                      } else {
                        setDlgState(() => dtcResult = "Önce OBD2 cihazını bağlayın.");
                      }
                    },
                    child: const Text("Kodu Sil", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                  ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text("Kapat", style: TextStyle(color: Colors.white70)),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _loadSongs() async {
    final List<File> found = [];
    final List<String> roots = [
      '/storage/emulated/0/Music',
      '/storage/emulated/0/Download',
      '/storage/emulated/0/Podcasts',
      '/storage/emulated/0/Ringtones',
      '/storage/emulated/0',
    ];
    try {
      final storageDir = Directory('/storage');
      if (await storageDir.exists()) {
        await for (final entity in storageDir.list()) {
          if (entity is Directory && !entity.path.contains('emulated') && !entity.path.contains('self')) {
            roots.add(entity.path);
          }
        }
      }
    } catch (_) {}

    for (final path in roots) {
      try {
        final dir = Directory(path);
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(recursive: path != '/storage/emulated/0', followLinks: false)) {
          if (entity is File) {
            final lower = entity.path.toLowerCase();
            if (lower.endsWith('.mp3') || lower.endsWith('.m4a') || lower.endsWith('.wav') || lower.endsWith('.flac')) {
              if (!found.any((f) => f.path == entity.path)) {
                found.add(entity);
              }
            }
          }
        }
      } catch (_) {}
    }

    found.sort((a, b) => a.path.split('/').last.compareTo(b.path.split('/').last));
    if (mounted) {
      setState(() => _songs = found);
    }
  }

  Future<void> _playSong(int index) async {
    if (_songs.isEmpty) {
      await _loadSongs();
      if (_songs.isEmpty) return;
      index = 0;
    }
    if (index < 0) index = _songs.length - 1;
    if (index >= _songs.length) index = 0;
    try {
      setState(() => _currentIndex = index);
      await _audioPlayer.setFilePath(_songs[index].path);
      await _audioPlayer.play();
    } catch (_) {}
  }
  
  

  void _openAppsMenu() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black,
      isScrollControlled: true,
      builder: (_) => const AppsDrawerSheet(),
    );
  }

  @override
  void dispose() {
    _obdPollingTimer?.cancel();
    _reconnectTimer?.cancel();
    _obdConnection?.dispose();
    _audioPlayer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final currentSong = (_currentIndex >= 0 && _currentIndex < _songs.length)
        ? _songs[_currentIndex]
        : null;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Container(
        color: Colors.black,

padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
child: Row(
children: [
Expanded(
flex: 28,
child: Column(
children: [
Expanded(
flex: 4,
child: _BlackCard(
child: InkWell(
onTap: () => InstalledApps.startApp("com.google.android.apps.maps"),
child: const Column(
crossAxisAlignment: CrossAxisAlignment.start,
mainAxisAlignment: MainAxisAlignment.spaceBetween,
children: [
Row(
children: [
Icon(Icons.navigation_rounded, color: Colors.cyanAccent, size: 20),
SizedBox(width: 8),
Text("NAVİGASYON", style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1)),
],
),
Center(child: Icon(Icons.map_outlined, size: 42, color: Colors.white24)),
Text("Haritayı Açmak İçin Dokun", style: TextStyle(fontSize: 12, color: Colors.white60)),
],
),
),
),
),
const SizedBox(height: 12),
Expanded(
flex: 5,
child: _BlackCard(
child: InkWell(
onTap: _showDtcDialog,
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
mainAxisAlignment: MainAxisAlignment.spaceBetween,
children: [
Row(
mainAxisAlignment: MainAxisAlignment.spaceBetween,
children: [
const Row(
children: [
Icon(Icons.speed_rounded, color: Colors.cyanAccent, size: 18),
SizedBox(width: 6),
Text("OBD2 TELEMETRİ", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
],
),
Container(
padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
decoration: BoxDecoration(
color: _obdConnected ? Colors.green.withValues(alpha: 0.25) : Colors.orange.withValues(alpha: 0.2),
borderRadius: BorderRadius.circular(6),
),
child: Text(
_obdStatus,
style: TextStyle(
fontSize: 10,
color: _obdConnected ? Colors.greenAccent : Colors.orangeAccent,
fontWeight: FontWeight.bold,
),
),
),
],
),
Row(
crossAxisAlignment: CrossAxisAlignment.baseline,
textBaseline: TextBaseline.alphabetic,
children: [
Text(
"$_rpm",
style: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold, color: Colors.white),
),
const SizedBox(width: 6),
const Text("RPM", style: TextStyle(fontSize: 13, color: Colors.cyanAccent)),
],
),
_infoRow("Motor Yükü", "%$_engineLoad", (_engineLoad / 100).clamp(0.0, 1.0), Colors.cyanAccent),
_infoRow("Hararet", "$_coolantTemp °C", (_coolantTemp / 120).clamp(0.0, 1.0),
_coolantTemp > 105 ? Colors.redAccent : Colors.cyanAccent),
Text("STFT: ${_stft.toStringAsFixed(1)}%   |   LTFT: ${_ltft.toStringAsFixed(1)}%", style: const TextStyle(color: Colors.white70, fontSize: 10, fontWeight: FontWeight.w600)),
],
),
),
),
),
],
),
),
Expanded(
flex: 42,
child: Stack(
alignment: Alignment.center,
children: [
            Positioned.fill(
             child: Padding(
               padding: const EdgeInsets.only(top: 34, bottom: 54),
               child: Column(
                 mainAxisAlignment: MainAxisAlignment.center,
                 children: [
                   Expanded(child: WebViewWidget(controller: _car3dController)),
                   
                   const SizedBox(height: 2),
                   const Text(
                     "MITSUBISHI CARISMA",
                     style: TextStyle(
                       color: Colors.cyanAccent,
                       fontSize: 13,
                       fontWeight: FontWeight.w800,
                       letterSpacing: 3.5,
                     ),
                   ),
                 ],
               ),
             ),
           ),
  
  
Positioned(
top: 2,
left: 8,
right: 8,
child: Container(
padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
decoration: BoxDecoration(
color: Colors.black.withValues(alpha: 0.8),
borderRadius: BorderRadius.circular(14),
border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.4), width: 1),
),
child: Row(
mainAxisAlignment: MainAxisAlignment.spaceAround,
children: [
GestureDetector(
onTap: () => setState(() => _showBigHud = !_showBigHud),
child: Container(
padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
decoration: BoxDecoration(
color: _showBigHud ? Colors.cyanAccent.withValues(alpha: 0.2) : Colors.transparent,
borderRadius: BorderRadius.circular(8),
border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.6)),
),
child: _hudMetric(Icons.speed_rounded, "HIZ", "$_speedKmh km/s", Colors.cyanAccent),
),
),
_hudMetric(Icons.thermostat_rounded, "HARARET", "$_coolantTemp °C",
_coolantTemp > 105 ? Colors.redAccent : Colors.white),
_hudMetric(Icons.battery_charging_full_rounded, "VOLTAJ", _voltage, Colors.greenAccent),
],
),
),
),
if (_showBigHud)
Positioned(
top: 50,
left: 6,
right: 6,
child: GestureDetector(
onTap: () => setState(() => _showBigHud = false),
child: Container(
padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
decoration: BoxDecoration(
color: Colors.black.withValues(alpha: 0.55),
borderRadius: BorderRadius.circular(20),
border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.5), width: 1.2),
),
child: Row(
mainAxisAlignment: MainAxisAlignment.spaceEvenly,
children: [
Column(
crossAxisAlignment: CrossAxisAlignment.end,
mainAxisSize: MainAxisSize.min,
children: [
_sideHudItem("DEVİR", "$_rpm RPM", Colors.cyanAccent),
const SizedBox(height: 10),
_sideHudItem("HARARET", "$_coolantTemp °C",
_coolantTemp > 105 ? Colors.redAccent : Colors.white),
],
),
Container(
width: 108,
height: 108,
decoration: BoxDecoration(
shape: BoxShape.circle,
color: Colors.black.withValues(alpha: 0.45),
border: Border.all(color: Colors.cyanAccent, width: 2),
),
child: Column(
mainAxisAlignment: MainAxisAlignment.center,
children: [
Text(
"$_speedKmh",
style: const TextStyle(
fontSize: 42,
fontWeight: FontWeight.w900,
color: Colors.cyanAccent,
height: 1.0,
),
),
const Text("KM/S", style: TextStyle(fontSize: 10, color: Colors.white70, letterSpacing: 2)),
],
),
),
Column(
crossAxisAlignment: CrossAxisAlignment.start,
mainAxisSize: MainAxisSize.min,
children: [
_sideHudItem("VOLTAJ", _voltage, Colors.greenAccent),
const SizedBox(height: 10),
_sideHudItem("YÜK", "%$_engineLoad", Colors.white),
],
),
],
),
),
),
),
Positioned(
bottom: 2,
child: Row(
mainAxisSize: MainAxisSize.min,
children: [
                    const _WavingFlagWidget(assetPath: 'assets/tr_flag.png'),
                    const SizedBox(width: 14),
                    ElevatedButton.icon(
                      onPressed: _openAppsMenu,
                      icon: const Icon(Icons.apps_rounded, color: Colors.cyanAccent),
                      label: const Text(
                        "MENÜ",
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, letterSpacing: 1.5),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.black,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                          side: const BorderSide(color: Colors.cyanAccent, width: 1.4),
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    GestureDetector(
                      onTap: _showTeamSelector,
                      child: _SpinningLogoWidget(assetPath: _teams[_teamIndex]['asset']),
                    ),
  
  
],
),
),
],
),
),
Expanded(
flex: 30,
child: _BlackCard(
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Row(
mainAxisAlignment: MainAxisAlignment.spaceBetween,
children: [
const Row(
children: [
Icon(Icons.usb_rounded, color: Colors.cyanAccent, size: 20),
SizedBox(width: 6),
Text("MÜZİK (USB / DAHİLİ)", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
],
),
IconButton(
icon: const Icon(Icons.refresh, size: 18, color: Colors.white60),
onPressed: _loadSongs,
padding: EdgeInsets.zero,
constraints: const BoxConstraints(),
)
],
),
const SizedBox(height: 8),
Container(
padding: const EdgeInsets.all(8),
decoration: BoxDecoration(
color: const Color(0xFF0A0A0A),
borderRadius: BorderRadius.circular(10),
border: Border.all(color: Colors.white12),
),
child: Column(
children: [
Text(
currentSong != null ? currentSong.path.split('/').last : "Şarkı Seçilmedi",

maxLines: 1,
overflow: TextOverflow.ellipsis,
style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.cyanAccent),
),
const SizedBox(height: 4),
Row(
mainAxisAlignment: MainAxisAlignment.spaceEvenly,
children: [
IconButton(
icon: const Icon(Icons.skip_previous_rounded),
onPressed: () => _playSong(_currentIndex - 1),
),
IconButton(
icon: Icon(_isPlaying ? Icons.pause_circle_filled : Icons.play_circle_fill,
size: 36, color: Colors.cyanAccent),
onPressed: () => _isPlaying ? _audioPlayer.pause() : _audioPlayer.play(),
),
IconButton(
icon: const Icon(Icons.skip_next_rounded),
onPressed: () => _playSong(_currentIndex + 1),
),
],
),
],
),
),
const SizedBox(height: 8),
Expanded(
child: _songs.isEmpty
? const Center(
child: Text("USB/Hafızada MP3 bulunamadı",
style: TextStyle(color: Colors.white54, fontSize: 12)))
: ListView.builder(
itemCount: _songs.length,
itemBuilder: (context, index) {
final song = _songs[index];
final isSelected = index == _currentIndex;
return ListTile(
dense: true,
contentPadding: const EdgeInsets.symmetric(horizontal: 6),
selected: isSelected,
selectedTileColor: Colors.cyanAccent.withValues(alpha: 0.15),
shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
leading: Icon(
isSelected ? Icons.equalizer_rounded : Icons.music_note_rounded,
color: isSelected ? Colors.cyanAccent : Colors.white54,
size: 18,
),
title: Text(
song.path.split('/').last,

maxLines: 1,
overflow: TextOverflow.ellipsis,
style: TextStyle(
fontSize: 13,
color: isSelected ? Colors.cyanAccent : Colors.white,
fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
),
),
onTap: () => _playSong(index),
);
},
),
),
],
),
),
),
],
),
),
);
}
Widget _badgeCircle(String assetPath, Color borderColor, Widget fallback) {

return Container(
width: 44,
height: 44,
padding: const EdgeInsets.all(4),
decoration: BoxDecoration(
color: Colors.black,
shape: BoxShape.circle,
border: Border.all(color: borderColor, width: 1.5),
),
child: ClipOval(
child: Image.asset(
assetPath,
fit: BoxFit.cover,
errorBuilder: (_, __, ___) => Center(child: fallback),
),
),
);
}
Widget _hudMetric(IconData icon, String label, String value, Color valueColor) {
return Row(
mainAxisSize: MainAxisSize.min,
children: [
Icon(icon, color: Colors.cyanAccent, size: 16),
const SizedBox(width: 4),
Column(
crossAxisAlignment: CrossAxisAlignment.start,
mainAxisSize: MainAxisSize.min,
children: [
Text(label, style: const TextStyle(fontSize: 8, color: Colors.white54)),
Text(value, style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: valueColor)),
],
),
],
);
}
Widget _sideHudItem(String label, String value, Color color) {
return Column(
crossAxisAlignment: CrossAxisAlignment.start,
mainAxisSize: MainAxisSize.min,
children: [
Text(label, style: const TextStyle(fontSize: 9, color: Colors.white54, letterSpacing: 1)),
Text(value, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: color)),
],
);
}
Widget _infoRow(String label, String value, double progress, Color barColor) {
return Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Row(
mainAxisAlignment: MainAxisAlignment.spaceBetween,
children: [
Text(label, style: const TextStyle(fontSize: 11, color: Colors.white70)),
Text(value, style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: barColor)),
],
),
const SizedBox(height: 3),
LinearProgressIndicator(
value: progress,
backgroundColor: Colors.white12,
color: barColor,
minHeight: 4,
),
],
);
}
}
class _BlackCard extends StatelessWidget {
final Widget child;
const _BlackCard({required this.child});
@override
Widget build(BuildContext context) {
return Container(
padding: const EdgeInsets.all(12),
decoration: BoxDecoration(
color: Colors.black,
borderRadius: BorderRadius.circular(16),
border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.3), width: 1),
),
child: child,
);
}
}
class AppsDrawerSheet extends StatelessWidget {
const AppsDrawerSheet({super.key});
@override
Widget build(BuildContext context) {
return Container(
color: Colors.black,
height: MediaQuery.of(context).size.height * 0.85,
child: Column(
children: [
const Padding(
padding: EdgeInsets.all(16),
child: Text("UYGULAMALAR", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, letterSpacing: 2)),
),
Expanded(
child: FutureBuilder<List>(
future: InstalledApps.getInstalledApps(true, true),
builder: (context, snapshot) {
if (!snapshot.hasData) {
return const Center(child: CircularProgressIndicator(color: Colors.cyanAccent));
}
final apps = snapshot.data!;
return GridView.builder(
padding: const EdgeInsets.all(16),
gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
crossAxisCount: 6,
mainAxisSpacing: 16,
crossAxisSpacing: 16,
),
itemCount: apps.length,
itemBuilder: (context, index) {
final app = apps[index];
return InkWell(
onTap: () => InstalledApps.startApp(app.packageName),
child: Column(
mainAxisAlignment: MainAxisAlignment.center,
children: [
if (app.icon != null) Image.memory(app.icon!, width: 44, height: 44),
const SizedBox(height: 6),
Text(app.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
],
),
);
},
);
},
),
),
],
),
);
}
}
class _WavingFlagWidget extends StatefulWidget {
  final String assetPath;
  const _WavingFlagWidget({required this.assetPath});

  @override
  State<_WavingFlagWidget> createState() => _WavingFlagWidgetState();
}

class _WavingFlagWidgetState extends State<_WavingFlagWidget> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat(reverse: true);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, child) {
        final t = (_ctrl.value - 0.5) * 2.0;
        final matrix = Matrix4.identity()
          ..setEntry(3, 2, 0.002)
          ..rotateY(t * 0.28)
          ..rotateZ(t * 0.06);
        return Transform(
          alignment: Alignment.centerLeft,
          transform: matrix,
          child: child,
        );
      },
      child: ClipOval(
        child: Image.asset(
          widget.assetPath,
          width: 48,
          height: 48,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const Icon(Icons.flag, color: Colors.redAccent, size: 42),
        ),
      ),
    );
  }
}

class _SpinningLogoWidget extends StatefulWidget {
  final String assetPath;
  const _SpinningLogoWidget({required this.assetPath});

  @override
  State<_SpinningLogoWidget> createState() => _SpinningLogoWidgetState();
}

class _SpinningLogoWidgetState extends State<_SpinningLogoWidget> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(seconds: 6))..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, child) {
        final angle = _ctrl.value * 6.2831853;
        final matrix = Matrix4.identity()
          ..setEntry(3, 2, 0.002)
          ..rotateY(angle);
        return Transform(
          alignment: Alignment.center,
          transform: matrix,
          child: child,
        );
      },
      child: Image.asset(
        widget.assetPath,
        width: 48,
        height: 48,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => const Icon(Icons.shield, color: Colors.white, size: 42),
      ),
    );
  }
}
