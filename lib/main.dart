import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

class _NoProxyHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (uri) => 'DIRECT';
    return client;
  }
}

void main() {
  HttpOverrides.global = _NoProxyHttpOverrides();
  runApp(const TeleprompterApp());
}

class TeleprompterApp extends StatelessWidget {
  const TeleprompterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Teleprompter Studio',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF3B82F6),
          surface: Color(0xFF111318),
        ),
      ),
      home: const TeleprompterHomePage(),
    );
  }
}

class TeleprompterHomePage extends StatefulWidget {
  const TeleprompterHomePage({super.key});

  @override
  State<TeleprompterHomePage> createState() => _TeleprompterHomePageState();
}

class _TeleprompterHomePageState extends State<TeleprompterHomePage> with WidgetsBindingObserver {
  static const _camChannel = MethodChannel('com.sonsino/native_camera');
  static const _envServerHost = String.fromEnvironment('TELEPROMPTER_HOST');

  // Connection & Mode
  bool _isRemoteMode = Platform.isMacOS;
  String _serverHost = Platform.isMacOS ? '127.0.0.1:3456' : _envServerHost;
  String _roomCode = 'LIVE';
  bool _wsConnected = false;
  int _presenceCount = 1;
  WebSocketChannel? _channel;
  StreamSubscription? _wsSub;

  // Prompter State
  String _script = '**Gancho forte nos primeiros 3 segundos!**\n\n[PAUSA]\n\n'
      'Se você grava Reels ou vídeos para o YouTube, sabe como é difícil olhar '
      'direto para a câmera sem perder o ritmo da fala.\n\n'
      'Com este teleprompter nativo em Flutter, o texto fica colado na lente no '
      'modo 9:16 e o vídeo salva direto no Fotos do iPhone.';
  String _format = '9:16'; // '9:16' | '16:9'
  bool _playing = false;
  double _speed = 45;
  double _fontSize = 34;
  double _textWidth = 360;
  double _zoneHeight = 0.38;
  bool _mirror = false;
  bool _cleanMode = false;

  // Camera & Recording State
  bool _cameraActive = false;
  bool _screenShareMode = false;
  Rect _camRect = const Rect.fromLTWH(0.71, 0.78, 0.26, 0.16);
  Rect _screenRect = const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
  bool _equalSplit = false;
  bool get _cameraOpen => _cameraActive || _screenShareMode;
  bool _useFrontCamera = true;
  bool _containFit = true;
  double _cameraZoom = 1.0;
  double _exposureBias = 0.0;
  String _videoFilter = 'normal'; // 'normal' | 'studio' | 'warm' | 'pro'
  Offset _dockOffset = const Offset(14, 140);
  bool _recording = false;
  int _recSeconds = 0;
  int _countdown = 0;
  bool _isApplyingRemoteScroll = false;
  int _lastScrollSyncMs = 0;
  bool _centerStageEnabled = false;
  bool _multicamArmed = false;
  String _activeScene = Platform.isMacOS ? 'mac' : 'iphone';
  int? _multicamStartMs;
  List<Map<String, dynamic>> _sceneCuts = [];
  Timer? _recTimer;
  Timer? _scrollTimer;
  bool _trimSilenceOnServer = false;
  double _manualScrollRatio = 0.0;
  double _trackpadSensitivity = 3.5;
  Completer<bool>? _cameraReadyCompleter;

  final ScrollController _scrollController = ScrollController();
  late final TextEditingController _scriptController;
  late final TextEditingController _hostController;
  late final TextEditingController _roomController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scriptController = TextEditingController(text: _script);
    _hostController = TextEditingController(text: _serverHost);
    _roomController = TextEditingController(text: _roomCode);
    _connectWS();
    if (Platform.isIOS) {
      _camChannel.setMethodCallHandler((call) async {
        if (!mounted) return;
        if (call.method == 'onBroadcastSaved') {
          _showSnack('✅ Gravação da tela do iPhone salva em Fotos!');
        } else if (call.method == 'onBroadcastStarted') {
          _runCountdown(from: 5);
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _checkIosBroadcastSaved());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && Platform.isIOS) {
      _checkIosBroadcastSaved();
    }
  }

  Future<void> _checkIosBroadcastSaved() async {
    try {
      final res = await _camChannel.invokeMethod('checkBroadcastVideo') as Map?;
      if (res?['saved'] == true && mounted) {
        _showSnack('✅ Gravação da tela do iPhone salva em Fotos!');
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recTimer?.cancel();
    _scrollTimer?.cancel();
    _wsSub?.cancel();
    _channel?.sink.close();
    _scrollController.dispose();
    _scriptController.dispose();
    _hostController.dispose();
    _roomController.dispose();
    super.dispose();
  }

  // ---------------- WebSocket Sync ----------------
  Future<String?> _discoverLocalServer() async {
    if (!Platform.isIOS) return null;
    try {
      final discovered = await _camChannel.invokeMethod<String>('discoverServer');
      if (discovered != null && discovered.isNotEmpty) {
        return discovered;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _connectWS({bool allowAutoDiscover = true}) async {
    _wsSub?.cancel();
    _channel?.sink.close();

    if (Platform.isIOS && _serverHost.trim().isEmpty && allowAutoDiscover) {
      final discovered = await _discoverLocalServer();
      if (discovered != null && mounted) {
        setState(() {
          _serverHost = discovered;
          _hostController.text = discovered;
        });
      }
    }

    if (_serverHost.trim().isEmpty) {
      if (mounted) setState(() => _wsConnected = false);
      return;
    }

    final role = _isRemoteMode ? 'remote' : 'prompter';
    final uri = Uri.parse('ws://$_serverHost/ws?room=$_roomCode&role=$role');
    try {
      final ch = WebSocketChannel.connect(uri);
      _channel = ch;
      await ch.ready.timeout(const Duration(seconds: 4));
      if (!mounted) return;
      setState(() => _wsConnected = true);

      _wsSub = ch.stream.listen(
        (raw) {
          if (!mounted) return;
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          final type = msg['type'];
          if (type == 'init' && msg['state'] is Map) {
            _applyRemotePatch(Map<String, dynamic>.from(msg['state'] as Map));
          } else if (type == 'state_patch' && msg['patch'] is Map) {
            _applyRemotePatch(Map<String, dynamic>.from(msg['patch'] as Map));
          } else if (type == 'presence') {
            setState(() => _presenceCount = (msg['count'] as num?)?.toInt() ?? 1);
          } else if (type == 'command') {
            final cmd = msg['command'];
            if (cmd == 'reset_scroll') {
              _resetScroll(broadcast: false);
            } else if (cmd == 'toggle_record') {
              _toggleRecording();
            } else if (cmd == 'stop_and_upload') {
              _stopRecordingAndUploadSilently();
            } else if (cmd == 'scroll_delta' && msg['value'] is num) {
              _scrollBy((msg['value'] as num).toDouble());
            } else if (cmd == 'scroll_to_ratio' && msg['value'] is num) {
              _scrollToRatio((msg['value'] as num).toDouble());
            }
          }
        },
        onError: (_) {
          if (mounted) setState(() => _wsConnected = false);
        },
        onDone: () {
          if (mounted) setState(() => _wsConnected = false);
        },
      );
    } catch (_) {
      if (Platform.isIOS && allowAutoDiscover) {
        final discovered = await _discoverLocalServer();
        if (discovered != null && discovered != _serverHost && mounted) {
          setState(() {
            _serverHost = discovered;
            _hostController.text = discovered;
          });
          await _connectWS(allowAutoDiscover: false);
          return;
        }
      }
      if (mounted) setState(() => _wsConnected = false);
    }
  }

  void _applyRemotePatch(Map<String, dynamic> patch) {
    setState(() {
      if (patch['script'] is String) {
        _script = patch['script'] as String;
        if (_scriptController.text != _script) {
          _scriptController.text = _script;
        }
      }
      if (patch['format'] is String) _format = patch['format'] as String;
      if (patch['speed'] is num) _speed = (patch['speed'] as num).toDouble();
      if (patch['fontSize'] is num) _fontSize = (patch['fontSize'] as num).toDouble();
      if (patch['textWidth'] is num) _textWidth = (patch['textWidth'] as num).toDouble().clamp(200, 900);
      if (patch['zoneHeight'] is num) {
        _zoneHeight = ((patch['zoneHeight'] as num).toDouble() / 100).clamp(0.25, 0.85);
      }
      if (patch['mirror'] is bool) _mirror = patch['mirror'] as bool;
      if (patch['multicamArmed'] is bool) _multicamArmed = patch['multicamArmed'] as bool;
      if (patch['activeScene'] is String) _activeScene = patch['activeScene'] as String;
      if (patch['multicamStartMs'] is int) _multicamStartMs = patch['multicamStartMs'] as int;
      if (patch['sceneCuts'] is List) {
        _sceneCuts = (patch['sceneCuts'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
      if (patch['playing'] is bool) {
        final nextPlay = patch['playing'] as bool;
        if (nextPlay != _playing) {
          _playing = nextPlay;
          if (_playing) {
            _startScrollLoop();
          } else {
            _stopScrollLoop();
          }
        }
      }
    });
  }

  void _sendPatch(Map<String, dynamic> patch) {
    _applyRemotePatch(patch);
    if (_channel != null && _wsConnected) {
      _channel!.sink.add(jsonEncode({'type': 'state_patch', 'patch': patch}));
    }
  }

  void _sendCommand(String command, {dynamic value}) {
    if (_channel != null && _wsConnected) {
      _channel!.sink.add(jsonEncode({
        'type': 'command',
        'command': command,
        if (value != null) 'value': value,
      }));
    }
  }

  void _scrollBy(double delta) {
    if (!_scrollController.hasClients) return;
    _isApplyingRemoteScroll = true;
    final max = _scrollController.position.maxScrollExtent;
    final target = (_scrollController.offset + delta).clamp(0.0, max);
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    ).whenComplete(() => _isApplyingRemoteScroll = false);
  }

  void _scrollToRatio(double ratio) {
    if (!_scrollController.hasClients) return;
    _isApplyingRemoteScroll = true;
    final max = _scrollController.position.maxScrollExtent;
    _scrollController.jumpTo((ratio.clamp(0.0, 1.0)) * max);
    Future.microtask(() => _isApplyingRemoteScroll = false);
  }

  // ---------------- Scroll Engine ----------------
  void _startScrollLoop() {
    _scrollTimer?.cancel();
    _scrollTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (!_playing || !_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      final next = _scrollController.offset + (_speed * 0.016);
      if (next >= max) {
        _sendPatch({'playing': false});
      } else {
        _isApplyingRemoteScroll = true;
        _scrollController.jumpTo(next);
        _isApplyingRemoteScroll = false;
        if (Platform.isMacOS && max > 0) {
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - _lastScrollSyncMs >= 120) {
            _lastScrollSyncMs = now;
            _sendCommand('scroll_to_ratio', value: (next / max).clamp(0.0, 1.0));
          }
        }
      }
    });
  }

  void _stopScrollLoop() {
    _scrollTimer?.cancel();
    _scrollTimer = null;
  }

  void _resetScroll({bool broadcast = true}) {
    _stopScrollLoop();
    setState(() => _playing = false);
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
    if (broadcast) {
      _sendCommand('reset_scroll');
    }
  }

  // ---------------- Native Camera & Recording ----------------
  Future<bool> _toggleCamera() async {
    if (_cameraActive) {
      if (_recording && !_screenShareMode) await _toggleRecording();
      await _camChannel.invokeMethod('stopCamera');
      if (mounted) {
        setState(() {
          _cameraActive = false;
          if (!_screenShareMode) _cleanMode = false;
        });
      }
      return false;
    }

    final completer = Completer<bool>();
    _cameraReadyCompleter = completer;
    setState(() {
      _cameraActive = true;
      _cleanMode = !_screenShareMode;
    });
    // Wait a frame so PlatformView is mounted before calling startCamera
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await _camChannel.invokeMethod('startCamera', {'useFront': _useFrontCamera});
        await _camChannel.invokeMethod('setFitMode', {'contain': false});
        if (!completer.isCompleted) completer.complete(true);
      } catch (e) {
        if (mounted) {
          setState(() {
            _cameraActive = false;
            if (!_screenShareMode) _cleanMode = false;
          });
          _showSnack('Erro ao abrir câmera: $e');
        }
        if (!completer.isCompleted) completer.complete(false);
      }
    });
    return completer.future;
  }

  Future<void> _runCountdown({int from = 5}) async {
    if (_countdown > 0) return;
    for (int n = from; n >= 1; n--) {
      if (!mounted) return;
      setState(() => _countdown = n);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (mounted) setState(() => _countdown = 0);
  }

  Future<void> _toggleScreenShare() async {
    if (Platform.isIOS) {
      try {
        await _camChannel.invokeMethod('startScreenBroadcast');
      } catch (e) {
        if (mounted) _showSnack('Erro ao iniciar gravação de tela: $e');
      }
      return;
    }
    if (!Platform.isMacOS) return;
    if (_screenShareMode) {
      if (_recording) await _toggleRecording();
      await _camChannel.invokeMethod('stopScreenCapture');
      if (mounted) {
        setState(() {
          _screenShareMode = false;
          if (!_cameraActive) _cleanMode = false;
        });
      }
      return;
    }

    Map? info;
    try {
      info = await _camChannel.invokeMethod('getScreenInfo') as Map?;
    } catch (e) {
      if (mounted) _showSnack('Erro ao listar telas/janelas: $e');
      return;
    }
    if (!mounted) return;
    final screenW = (info?['width'] as num?)?.toDouble() ?? 1440;
    final screenH = (info?['height'] as num?)?.toDouble() ?? 900;
    final windows = (info?['windows'] as List?)?.cast<Map>() ?? [];

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: const Color(0xCC111318),
                border: Border.all(color: Colors.white24),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      '🖥 Escolher o que compartilhar',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _startScreenWithCrop(null);
                      },
                      child: const Text('Desktop Inteiro (Tela Cheia)'),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _startScreenWithCrop({
                              'x': 0.0,
                              'y': 0.0,
                              'w': screenW / 2,
                              'h': screenH,
                            });
                          },
                          child: const Text('Metade Esquerda'),
                        ),
                        OutlinedButton(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _startScreenWithCrop({
                              'x': screenW / 2,
                              'y': 0.0,
                              'w': screenW / 2,
                              'h': screenH,
                            });
                          },
                          child: const Text('Metade Direita'),
                        ),
                        OutlinedButton(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _startScreenWithCrop({
                              'x': screenW * 0.15,
                              'y': screenH * 0.1,
                              'w': screenW * 0.7,
                              'h': screenH * 0.8,
                            });
                          },
                          child: const Text('Centro da Tela'),
                        ),
                      ],
                    ),
                    if (windows.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      const Text('Janelas Abertas:', style: TextStyle(fontSize: 13, color: Colors.white70)),
                      const SizedBox(height: 6),
                      for (final w in windows.take(8))
                        ListTile(
                          dense: true,
                          leading: const Icon(Icons.web_asset, size: 18),
                          title: Text(
                            '${w['title'] ?? w['owner']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            _startScreenWithCrop({
                              'windowId': w['windowId'],
                              'x': (w['x'] as num).toDouble(),
                              'y': (w['y'] as num).toDouble(),
                              'w': (w['w'] as num).toDouble(),
                              'h': (w['h'] as num).toDouble(),
                            });
                          },
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _startScreenWithCrop(Map<String, dynamic>? crop) async {
    final completer = Completer<bool>();
    _cameraReadyCompleter = completer;
    setState(() {
      _screenShareMode = true;
      _cleanMode = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await _camChannel.invokeMethod('startScreenCapture', crop);
        await _camChannel.invokeMethod('setFitMode', {'contain': true});
        if (!completer.isCompleted) completer.complete(true);
      } catch (e) {
        if (mounted) {
          setState(() {
            _screenShareMode = false;
          });
          _showSnack('Erro ao compartilhar tela: $e');
        }
        if (!completer.isCompleted) completer.complete(false);
      }
    });
  }

  void _toggleMulticamArm() {
    final next = !_multicamArmed;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final startScene = Platform.isMacOS ? 'mac' : 'iphone';
    _sendPatch({
      'multicamArmed': next,
      'activeScene': startScene,
      'multicamStartMs': next ? nowMs : null,
      'sceneCuts': next ? [{'device': startScene, 'atSec': 0.0}] : [],
    });
    _showSnack(next
        ? '🎬 Sincronização de cenas ARMADA ($startScene)'
        : '⏹ Sincronização de cenas desarmada');
  }

  void _switchActiveScene() {
    if (!_multicamArmed) return;
    final next = _activeScene == 'mac' ? 'iphone' : 'mac';
    final startMs = _multicamStartMs ?? DateTime.now().millisecondsSinceEpoch;
    final atSec = ((DateTime.now().millisecondsSinceEpoch - startMs) / 1000.0)
        .clamp(0.0, 36000.0);
    final updatedCuts = [
      ..._sceneCuts,
      {'device': next, 'atSec': atSec},
    ];
    _sendPatch({
      'activeScene': next,
      'multicamStartMs': startMs,
      'sceneCuts': updatedCuts,
    });
  }

  Future<void> _uploadMulticamClip(String filePath) async {
    try {
      final dev = Platform.isMacOS ? 'mac' : 'iphone';
      final bytes = await File(filePath).readAsBytes();
      final uri = Uri.parse('http://$_serverHost/api/multicam-upload?room=$_roomCode&device=$dev');
      final res = await http.post(uri, body: bytes);
      if (res.statusCode == 200 && mounted) {
        _showSnack('✅ Clipe do ${dev == 'mac' ? 'Mac' : 'iPhone'} enviado para compilação!');
      }
    } catch (_) {}
  }

  Future<void> _stopRecordingAndUploadSilently() async {
    if (!_recording) return;
    _recTimer?.cancel();
    if (mounted) setState(() => _recording = false);
    try {
      final res = await _camChannel.invokeMethod('stopRecording', {
        'isVertical': _format == '9:16',
      });
      if (res is Map) {
        final filePath = res['path'] as String?;
        if (filePath != null) {
          await _uploadMulticamClip(filePath);
        }
      }
    } catch (_) {}
  }

  Future<void> _compileMulticamOnServer() async {
    try {
      _showSnack('⏹ Parando Mac & iPhone e compilando cenas...');
      _channel?.sink.add(jsonEncode({
        'type': 'command',
        'command': 'stop_and_upload',
      }));
      await _stopRecordingAndUploadSilently();

      final uri = Uri.parse('http://$_serverHost/api/multicam-compile');
      http.Response? res;
      for (int attempt = 0; attempt < 12; attempt++) {
        res = await http.post(
          uri,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'room': _roomCode, 'cuts': _sceneCuts}),
        );
        if (res.statusCode == 200) break;
        if (res.statusCode == 400 && attempt < 11) {
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        break;
      }
      if (res != null && res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final outPath = data['path'] as String?;
        if (outPath != null && mounted) {
          _showPostRecordingDialog(outPath, savedToPhotos: false);
        }
      } else if (res != null) {
        final err = jsonDecode(res.body)['error'] ?? res.body;
        if (mounted) _showSnack('Erro ao compilar: $err');
      }
    } catch (e) {
      if (mounted) _showSnack('Erro ao compilar multicâmera: $e');
    }
  }

  Future<void> _toggleRecording() async {
    if (!_cameraOpen) {
      final ok = await _toggleCamera();
      if (!ok) return;
    } else if (_cameraReadyCompleter != null && !_cameraReadyCompleter!.isCompleted) {
      final ok = await _cameraReadyCompleter!.future;
      if (!ok) return;
    }

    if (_recording) {
      _recTimer?.cancel();
      setState(() => _recording = false);
      try {
        final res = await _camChannel.invokeMethod('stopRecording', {
          'isVertical': _format == '9:16',
        });
        if (res is Map) {
          final filePath = res['path'] as String?;
          final savedToPhotos = res['savedToPhotos'] == true;
          if (filePath != null) {
            if (_multicamArmed) {
              unawaited(_uploadMulticamClip(filePath));
            }
            _showPostRecordingDialog(filePath, savedToPhotos: savedToPhotos);
          }
        }
      } catch (e) {
        _showSnack('Erro ao finalizar gravação: $e');
      }
      return;
    }

    try {
      await _camChannel.invokeMethod('startRecording');
      _recSeconds = 0;
      setState(() {
        _recording = true;
        _cleanMode = true;
      });
      _recTimer?.cancel();
      _recTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => _recSeconds += 1);
      });
    } catch (e) {
      _showSnack('Erro ao iniciar gravação: $e');
    }
  }

  Future<void> _uploadForSilenceTrim(String filePath) async {
    _showSnack('Cortando silêncios no servidor...');
    try {
      final bytes = await File(filePath).readAsBytes();
      final name = 'flutter-${DateTime.now().millisecondsSinceEpoch}.mp4';
      final uri = Uri.parse('http://$_serverHost/api/recordings?name=$name&trimSilence=1');
      final res = await http.post(uri, headers: {'Content-Type': 'video/mp4'}, body: bytes);
      if (res.statusCode == 201) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final downloadUrl = data['downloadUrl'] as String?;
        final editedName = (data['filename'] as String?) ?? name;
        if (downloadUrl != null) {
          final dlRes = await http.get(Uri.parse('http://$_serverHost$downloadUrl'));
          if (dlRes.statusCode == 200) {
            final localEdited = File('${File(filePath).parent.path}/$editedName');
            await localEdited.writeAsBytes(dlRes.bodyBytes);
            _showPostRecordingDialog(
              localEdited.path,
              title: data['edited'] == true
                  ? 'Silêncios Cortados!'
                  : 'Vídeo Processado!',
            );
            return;
          }
        }
        _showSnack('Processado no servidor, mas não foi possível baixar a cópia.');
      } else {
        _showSnack('Erro ao cortar silêncio (${res.statusCode}).');
      }
    } catch (_) {
      _showSnack('Servidor local offline em $_serverHost (necessário para cortar silêncio).');
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }

  void _showPostRecordingDialog(
    String filePath, {
    bool savedToPhotos = false,
    String title = 'Vídeo Gravado!',
  }) {
    if (!mounted) return;
    final file = File(filePath);
    final sizeMb = file.existsSync()
        ? (file.lengthSync() / (1024 * 1024)).toStringAsFixed(1)
        : '0.0';

    showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: const Color(0xFF111318),
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Tamanho: $sizeMb MB'),
              const SizedBox(height: 6),
              Text(
                savedToPhotos
                    ? 'Já foi salvo também no app Fotos do iPhone.'
                    : 'Escolha onde deseja salvar o arquivo MP4:',
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 8),
              SelectableText(
                filePath,
                style: const TextStyle(fontSize: 11, color: Colors.white54),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Fechar'),
            ),
            OutlinedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                await _uploadForSilenceTrim(filePath);
              },
              child: const Text('Cortar Silêncio'),
            ),
            if (Platform.isMacOS) ...[
              OutlinedButton(
                onPressed: () async {
                  await _camChannel.invokeMethod('revealInFinder', {'path': filePath});
                },
                child: const Text('Mostrar no Finder'),
              ),
              FilledButton(
                onPressed: () async {
                  final savedPath = await _camChannel.invokeMethod('saveAs', {'path': filePath});
                  if (savedPath is String && ctx.mounted) {
                    Navigator.pop(ctx);
                    _showSnack('Salvo em: $savedPath');
                  }
                },
                child: const Text('Salvar como...'),
              ),
            ],
          ],
        );
      },
    );
  }

  // ---------------- Formatted Prompter Spans ----------------
  List<InlineSpan> _buildScriptSpans(String raw) {
    final spans = <InlineSpan>[];
    final pattern = RegExp(r'\*\*(.+?)\*\*|\[PAUSA\]', caseSensitive: false);
    int last = 0;
    for (final m in pattern.allMatches(raw)) {
      if (m.start > last) {
        spans.add(TextSpan(text: raw.substring(last, m.start)));
      }
      final full = m.group(0)!;
      if (full.toUpperCase() == '[PAUSA]') {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 4),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0x383B82F6),
                border: Border.all(color: const Color(0x883B82F6)),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                'PAUSA',
                style: TextStyle(
                  fontSize: _fontSize * 0.45,
                  color: const Color(0xFF93C5FD),
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        );
      } else {
        spans.add(
          TextSpan(
            text: m.group(1),
            style: const TextStyle(color: Color(0xFFFACC15)),
          ),
        );
      }
      last = m.end;
    }
    if (last < raw.length) {
      spans.add(TextSpan(text: raw.substring(last)));
    }
    return spans;
  }

  void _openScriptModal() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF111318),
      builder: (ctx) {
        return Padding(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 16,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Colar / Editar Roteiro',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _scriptController,
                maxLines: 8,
                decoration: const InputDecoration(
                  hintText: 'Cole seu roteiro aqui...',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              ElevatedButton(
                onPressed: () {
                  _sendPatch({'script': _scriptController.text});
                  Navigator.pop(ctx);
                },
                child: const Text('Aplicar no Teleprompter'),
              ),
            ],
          ),
        );
      },
    );
  }

  // ---------------- Build ----------------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Stack(
          children: [
            Column(
              children: [
                if (!_cleanMode) _buildTopBar(),
                Expanded(
                  child: _isRemoteMode ? _buildRemoteView() : _buildPrompterView(),
                ),
              ],
            ),
            if (_countdown > 0)
              Positioned.fill(
                child: IgnorePointer(
                  child: Container(
                    color: Colors.black.withValues(alpha: 0.5),
                    alignment: Alignment.center,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '$_countdown',
                          style: const TextStyle(
                            fontSize: 120,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                            shadows: [Shadow(blurRadius: 24, color: Colors.black)],
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'GRAVANDO TELA',
                          style: TextStyle(
                            fontSize: 14,
                            letterSpacing: 2,
                            fontWeight: FontWeight.bold,
                            color: Colors.redAccent,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFF111318),
        border: Border(bottom: BorderSide(color: Colors.white12)),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.circle,
                size: 10,
                color: _wsConnected ? Colors.greenAccent : Colors.redAccent,
              ),
              const SizedBox(width: 6),
              const Text('Teleprompter', style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFF1A1D24),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text('Sala: $_roomCode', style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Prompter')),
              ButtonSegment(value: true, label: Text('Controle Mac')),
            ],
            selected: {_isRemoteMode},
            onSelectionChanged: (s) => setState(() => _isRemoteMode = s.first),
          ),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: '9:16', label: Text('9:16 Reels')),
              ButtonSegment(value: '16:9', label: Text('16:9 YT')),
            ],
            selected: {_format},
            onSelectionChanged: (s) => _sendPatch({'format': s.first}),
          ),
        ],
      ),
    );
  }

  Color? _activeOverlayTint() {
    switch (_videoFilter) {
      case 'studio':
        return Colors.white.withValues(alpha: 0.12);
      case 'warm':
        return const Color(0xFFFFB74D).withValues(alpha: 0.14);
      case 'pro':
        return const Color(0xFF0F172A).withValues(alpha: 0.16);
      default:
        return null;
    }
  }

  void _openEffectsSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                child: Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xCC111318),
                    border: Border.all(color: Colors.white24),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text(
                        '✨ Efeitos & Filtros de Câmera',
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        icon: const Icon(Icons.blur_on),
                        label: const Text('Abrir Painel Apple (Desfoque / Luz de Estúdio)'),
                        onPressed: () async {
                          await _camChannel.invokeMethod('openVideoEffects');
                          if (mounted) {
                            _showSnack('Se sua câmera suportar, o painel da Apple aparece na barra superior (Control Center).');
                          }
                        },
                      ),
                      const SizedBox(height: 14),
                      const Text('Filtro Visual ao Vivo:', style: TextStyle(fontSize: 13, color: Colors.white70)),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final entry in const {
                            'normal': 'Original',
                            'studio': 'Estúdio Claro',
                            'warm': 'Cinema Quente',
                            'pro': 'Contraste Pro',
                          }.entries)
                            ChoiceChip(
                              label: Text(entry.value),
                              selected: _videoFilter == entry.key,
                              onSelected: (_) {
                                setState(() => _videoFilter = entry.key);
                                setSheetState(() {});
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildNativeCameraLayer() {
    if (!_cameraOpen) return const SizedBox.shrink();
    Widget cam;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      cam = const UiKitView(viewType: 'com.sonsino/native_camera_view');
    } else if (defaultTargetPlatform == TargetPlatform.macOS) {
      cam = const AppKitView(viewType: 'com.sonsino/native_camera_view');
    } else {
      cam = const SizedBox.shrink();
    }
    final tint = _activeOverlayTint();
    if (tint == null) return cam;
    return Stack(
      fit: StackFit.expand,
      children: [
        cam,
        IgnorePointer(child: Container(color: tint)),
      ],
    );
  }

  void _syncCameraPip() {
    if (!Platform.isMacOS) return;
    _camChannel.invokeMethod('setCameraPip', {
      'rx': _camRect.left,
      'ry': _camRect.top,
      'rw': _camRect.width,
      'rh': _camRect.height,
    });
  }

  void _syncScreenFrame() {
    if (!Platform.isMacOS) return;
    _camChannel.invokeMethod('setScreenFrame', {
      'rx': _screenRect.left,
      'ry': _screenRect.top,
      'rw': _screenRect.width,
      'rh': _screenRect.height,
      'equalSplit': _equalSplit,
    });
  }

  void _toggleEqualSplit() {
    if (!Platform.isMacOS) return;
    setState(() {
      _equalSplit = !_equalSplit;
      if (_equalSplit) {
        if (_format == '9:16') {
          _screenRect = const Rect.fromLTWH(0.02, 0.02, 0.96, 0.47);
          _camRect = const Rect.fromLTWH(0.02, 0.51, 0.96, 0.47);
        } else {
          _screenRect = const Rect.fromLTWH(0.02, 0.02, 0.47, 0.96);
          _camRect = const Rect.fromLTWH(0.51, 0.02, 0.47, 0.96);
        }
      } else {
        _screenRect = const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
        _camRect = const Rect.fromLTWH(0.71, 0.78, 0.26, 0.16);
      }
    });
    _camChannel.invokeMethod('setEqualSplit', {'enabled': _equalSplit});
    _syncScreenFrame();
    _syncCameraPip();
  }

  Rect _applyRectDelta(
    Rect rect, {
    required double dx,
    required double dy,
    required double boxW,
    required double boxH,
    required bool left,
    required bool right,
    required bool top,
    required bool bottom,
    required bool moveOnly,
    double minW = 0.10,
    double minH = 0.08,
  }) {
    final ndx = dx / boxW;
    final ndy = dy / boxH;
    if (moveOnly) {
      final nx = (rect.left + ndx).clamp(0.0, 1.0 - rect.width);
      final ny = (rect.top + ndy).clamp(0.0, 1.0 - rect.height);
      return Rect.fromLTWH(nx, ny, rect.width, rect.height);
    }
    var l = rect.left;
    var t = rect.top;
    var r = rect.right;
    var b = rect.bottom;
    if (left) l = (l + ndx).clamp(0.0, r - minW);
    if (right) r = (r + ndx).clamp(l + minW, 1.0);
    if (top) t = (t + ndy).clamp(0.0, b - minH);
    if (bottom) b = (b + ndy).clamp(t + minH, 1.0);
    return Rect.fromLTRB(l, t, r, b);
  }

  Widget _buildResizableFrame({
    required Rect normRect,
    required double boxW,
    required double boxH,
    required bool allowBodyDrag,
    required double minW,
    required double minH,
    required void Function(Rect updated) onChanged,
    Widget? pill,
    Alignment pillAlignment = Alignment.topRight,
  }) {
    final fLeft = normRect.left * boxW;
    final fTop = normRect.top * boxH;
    final fW = normRect.width * boxW;
    final fH = normRect.height * boxH;

    Widget edgeHandle({
      double? left,
      double? right,
      double? top,
      double? bottom,
      double? width,
      double? height,
      required MouseCursor cursor,
      bool l = false,
      bool r = false,
      bool t = false,
      bool b = false,
      bool isCorner = false,
    }) {
      return Positioned(
        left: left,
        right: right,
        top: top,
        bottom: bottom,
        width: width,
        height: height,
        child: MouseRegion(
          cursor: cursor,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (d) {
              final next = _applyRectDelta(
                normRect,
                dx: d.delta.dx,
                dy: d.delta.dy,
                boxW: boxW,
                boxH: boxH,
                left: l,
                right: r,
                top: t,
                bottom: b,
                moveOnly: false,
                minW: minW,
                minH: minH,
              );
              onChanged(next);
            },
            child: isCorner
                ? Center(
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.85),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.black54, width: 1),
                      ),
                    ),
                  )
                : const SizedBox.expand(),
          ),
        ),
      );
    }

    return Positioned(
      left: fLeft,
      top: fTop,
      width: fW,
      height: fH,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (allowBodyDrag)
            Positioned.fill(
              child: MouseRegion(
                cursor: SystemMouseCursors.grab,
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onPanUpdate: (d) {
                    final next = _applyRectDelta(
                      normRect,
                      dx: d.delta.dx,
                      dy: d.delta.dy,
                      boxW: boxW,
                      boxH: boxH,
                      left: false,
                      right: false,
                      top: false,
                      bottom: false,
                      moveOnly: true,
                      minW: minW,
                      minH: minH,
                    );
                    onChanged(next);
                  },
                  child: const SizedBox.expand(),
                ),
              ),
            ),
          if (!_cleanMode) ...[
            // 4 edges
            edgeHandle(left: 12, right: 12, top: 0, height: 10, cursor: SystemMouseCursors.resizeUpDown, t: true),
            edgeHandle(left: 12, right: 12, bottom: 0, height: 10, cursor: SystemMouseCursors.resizeUpDown, b: true),
            edgeHandle(left: 0, top: 12, bottom: 12, width: 10, cursor: SystemMouseCursors.resizeLeftRight, l: true),
            edgeHandle(right: 0, top: 12, bottom: 12, width: 10, cursor: SystemMouseCursors.resizeLeftRight, r: true),
            // 4 corners
            edgeHandle(left: -2, top: -2, width: 16, height: 16, cursor: SystemMouseCursors.resizeUpLeftDownRight, l: true, t: true, isCorner: true),
            edgeHandle(right: -2, top: -2, width: 16, height: 16, cursor: SystemMouseCursors.resizeUpRightDownLeft, r: true, t: true, isCorner: true),
            edgeHandle(left: -2, bottom: -2, width: 16, height: 16, cursor: SystemMouseCursors.resizeUpRightDownLeft, l: true, b: true, isCorner: true),
            edgeHandle(right: -2, bottom: -2, width: 16, height: 16, cursor: SystemMouseCursors.resizeUpLeftDownRight, r: true, b: true, isCorner: true),
            if (pill != null)
              Align(
                alignment: pillAlignment,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: pill,
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildPipInteractiveOverlay() {
    if (!Platform.isMacOS || !_screenShareMode) {
      return const SizedBox.shrink();
    }
    return Positioned.fill(
      child: Center(
        child: AspectRatio(
          aspectRatio: _format == '9:16' ? 9 / 16 : 16 / 9,
          child: LayoutBuilder(
            builder: (ctx, constraints) {
              final boxW = constraints.maxWidth;
              final boxH = constraints.maxHeight;
              if (boxW <= 100 || boxH <= 100) return const SizedBox.shrink();

              final isScreenFull = _screenRect.width >= 0.99 && _screenRect.height >= 0.99;

              final screenPill = Container(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: Colors.white24),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(left: 8, right: 2),
                      child: Text('🖥', style: TextStyle(fontSize: 12)),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _equalSplit = false;
                          final nw = (_screenRect.width - 0.1).clamp(0.15, 1.0);
                          final nh = (_screenRect.height - 0.1).clamp(0.12, 1.0);
                          final nx = _screenRect.left.clamp(0.0, 1.0 - nw);
                          final ny = _screenRect.top.clamp(0.0, 1.0 - nh);
                          _screenRect = Rect.fromLTWH(nx, ny, nw, nh);
                        });
                        _syncScreenFrame();
                      },
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        child: Text('−', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      ),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _equalSplit = false;
                          final nw = (_screenRect.width + 0.1).clamp(0.15, 1.0);
                          final nh = (_screenRect.height + 0.1).clamp(0.12, 1.0);
                          final nx = _screenRect.left.clamp(0.0, 1.0 - nw);
                          final ny = _screenRect.top.clamp(0.0, 1.0 - nh);
                          _screenRect = Rect.fromLTWH(nx, ny, nw, nh);
                        });
                        _syncScreenFrame();
                      },
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        child: Text('+', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      ),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _equalSplit = false;
                          final nx = ((1.0 - _screenRect.width) / 2.0).clamp(0.0, 1.0 - _screenRect.width);
                          _screenRect = Rect.fromLTWH(nx, _screenRect.top, _screenRect.width, _screenRect.height);
                        });
                        _syncScreenFrame();
                      },
                      child: const Tooltip(
                        message: 'Centralizar horizontalmente',
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          child: Text('↔', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        ),
                      ),
                    ),
                    if (_cameraActive)
                      InkWell(
                        onTap: _toggleEqualSplit,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          child: Text(
                            _equalSplit ? '✓ 50/50' : '⚖️ 50/50',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                              color: _equalSplit ? Colors.tealAccent : Colors.white,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );

              final camPill = Container(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: Colors.white24),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: () {
                        setState(() {
                          _equalSplit = false;
                          final nw = (_camRect.width - 0.06).clamp(0.10, 1.0);
                          final nh = (_camRect.height - 0.06).clamp(0.08, 1.0);
                          final nx = _camRect.left.clamp(0.0, 1.0 - nw);
                          final ny = _camRect.top.clamp(0.0, 1.0 - nh);
                          _camRect = Rect.fromLTWH(nx, ny, nw, nh);
                        });
                        _syncCameraPip();
                      },
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        child: Text('−', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      ),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _equalSplit = false;
                          final nw = (_camRect.width + 0.06).clamp(0.10, 1.0);
                          final nh = (_camRect.height + 0.06).clamp(0.08, 1.0);
                          final nx = _camRect.left.clamp(0.0, 1.0 - nw);
                          final ny = _camRect.top.clamp(0.0, 1.0 - nh);
                          _camRect = Rect.fromLTWH(nx, ny, nw, nh);
                        });
                        _syncCameraPip();
                      },
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        child: Text('+', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      ),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _equalSplit = false;
                          final nx = ((1.0 - _camRect.width) / 2.0).clamp(0.0, 1.0 - _camRect.width);
                          _camRect = Rect.fromLTWH(nx, _camRect.top, _camRect.width, _camRect.height);
                        });
                        _syncCameraPip();
                      },
                      child: const Tooltip(
                        message: 'Centralizar horizontalmente',
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          child: Text('↔', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        ),
                      ),
                    ),
                  ],
                ),
              );

              return Stack(
                children: [
                  _buildResizableFrame(
                    normRect: _screenRect,
                    boxW: boxW,
                    boxH: boxH,
                    allowBodyDrag: !isScreenFull,
                    minW: 0.15,
                    minH: 0.12,
                    pill: screenPill,
                    pillAlignment: Alignment.bottomLeft,
                    onChanged: (next) {
                      setState(() {
                        _equalSplit = false;
                        _screenRect = next;
                      });
                      _syncScreenFrame();
                    },
                  ),
                  if (_cameraActive)
                    _buildResizableFrame(
                      normRect: _camRect,
                      boxW: boxW,
                      boxH: boxH,
                      allowBodyDrag: true,
                      minW: 0.10,
                      minH: 0.08,
                      pill: camPill,
                      pillAlignment: Alignment.topRight,
                      onChanged: (next) {
                        setState(() {
                          _equalSplit = false;
                          _camRect = next;
                        });
                        _syncCameraPip();
                      },
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPrompterView() {
    final screenH = MediaQuery.of(context).size.height;
    final stageHeight = _format == '9:16' ? screenH * _zoneHeight : screenH;

    return Stack(
      children: [
        if (_cameraOpen)
          Positioned.fill(
            child: Center(
              child: AspectRatio(
                aspectRatio: _format == '9:16' ? 9 / 16 : 16 / 9,
                child: ClipRect(child: _buildNativeCameraLayer()),
              ),
            ),
          ),
        // Text zone aligned near the front camera lens
        Align(
          alignment: Alignment.topCenter,
          child: Container(
            width: _textWidth,
            height: stageHeight,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black.withValues(alpha: _cameraOpen ? 0.52 : 0.95),
                  Colors.black.withValues(alpha: _cameraOpen ? 0.0 : 0.85),
                ],
              ),
            ),
            child: Column(
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 8, bottom: 6),
                  child: Text(
                    'OLHE PERTO DA CÂMERA ▲',
                    style: TextStyle(
                      fontSize: 11,
                      letterSpacing: 1.0,
                      color: Color(0xCCFACC15),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Expanded(
                  child: Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.diagonal3Values(_mirror ? -1.0 : 1.0, 1.0, 1.0),
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        if (notification is ScrollUpdateNotification &&
                            !_isApplyingRemoteScroll &&
                            !_playing &&
                            _scrollController.hasClients) {
                          final max = _scrollController.position.maxScrollExtent;
                          if (max > 0) {
                            final now = DateTime.now().millisecondsSinceEpoch;
                            if (now - _lastScrollSyncMs >= 60) {
                              _lastScrollSyncMs = now;
                              final ratio = (_scrollController.offset / max).clamp(0.0, 1.0);
                              _sendCommand('scroll_to_ratio', value: ratio);
                            }
                          }
                        }
                        return false;
                      },
                      child: SingleChildScrollView(
                        controller: _scrollController,
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                      child: Column(
                        children: [
                          RichText(
                            textAlign: TextAlign.center,
                            text: TextSpan(
                              style: TextStyle(
                                fontSize: _fontSize,
                                height: 1.4,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                              children: _buildScriptSpans(_script),
                            ),
                          ),
                            SizedBox(height: screenH * 0.45),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        _buildPipInteractiveOverlay(),
        if (_countdown > 0)
          Positioned.fill(
            child: IgnorePointer(
              child: Container(
                color: Colors.black.withValues(alpha: 0.45),
                alignment: Alignment.center,
                child: Text(
                  '$_countdown',
                  style: const TextStyle(
                    fontSize: 110,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                    shadows: [Shadow(blurRadius: 24, color: Colors.black)],
                  ),
                ),
              ),
            ),
          ),
        // Floating draggable Glassmorphism vertical dock on left (minimal bar in clean mode)
        if (_cleanMode)
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 14, left: 12, right: 12),
              child: _buildMinimalBar(),
            ),
          )
        else
          Positioned(
            left: _dockOffset.dx,
            top: _dockOffset.dy,
            child: GestureDetector(
              onPanUpdate: (d) {
                setState(() {
                  _dockOffset = Offset(
                    (_dockOffset.dx + d.delta.dx).clamp(4.0, MediaQuery.of(context).size.width - 180),
                    (_dockOffset.dy + d.delta.dy).clamp(4.0, MediaQuery.of(context).size.height - 220),
                  );
                });
              },
              child: _buildVerticalGlassDock(),
            ),
          ),
      ],
    );
  }

  Widget _buildVerticalGlassDock() {
    final mm = (_recSeconds ~/ 60).toString().padLeft(2, '0');
    final ss = (_recSeconds % 60).toString().padLeft(2, '0');

    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          width: 158,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.09),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Center(
                child: Icon(Icons.drag_indicator, size: 18, color: Colors.white54),
              ),
              const SizedBox(height: 6),
              FilledButton(
                onPressed: () => _sendPatch({'playing': !_playing}),
                child: Text(_playing ? '⏸ Pausar' : '▶ Iniciar'),
              ),
              const SizedBox(height: 6),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: _recording ? Colors.red : const Color(0xFFDC2626),
                  foregroundColor: Colors.white,
                ),
                onPressed: _toggleRecording,
                child: Text(_recording ? '■ $mm:$ss' : '● Gravar'),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                onPressed: _toggleCamera,
                child: Text(_cameraActive ? '📷 Fechar' : '📷 Câmera'),
              ),
              if (Platform.isMacOS || Platform.isIOS) ...[
                const SizedBox(height: 6),
                OutlinedButton(
                  onPressed: _toggleScreenShare,
                  child: Text(
                    Platform.isIOS
                        ? '📱 Tela iPhone'
                        : (_screenShareMode ? '🖥 Parar Tela' : '🖥 Tela Mac'),
                  ),
                ),
                const SizedBox(height: 6),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _centerStageEnabled ? Colors.tealAccent : null,
                  ),
                  onPressed: () async {
                    bool? cs;
                    if (Platform.isMacOS && _cameraOpen) {
                      try {
                        cs = await _camChannel.invokeMethod('toggleCenterStage') as bool?;
                      } catch (_) {}
                    }
                    setState(() {
                      if (cs != null) _centerStageEnabled = cs;
                      _equalSplit = false;
                      final snx = ((1.0 - _screenRect.width) / 2.0).clamp(0.0, 1.0 - _screenRect.width);
                      _screenRect = Rect.fromLTWH(snx, _screenRect.top, _screenRect.width, _screenRect.height);
                      final cnx = ((1.0 - _camRect.width) / 2.0).clamp(0.0, 1.0 - _camRect.width);
                      _camRect = Rect.fromLTWH(cnx, _camRect.top, _camRect.width, _camRect.height);
                    });
                    if (_screenShareMode) _syncScreenFrame();
                    if (_cameraActive) _syncCameraPip();
                    _showSnack(
                      _centerStageEnabled
                          ? '↔ Palco Central nativo ativado'
                          : '↔ Centralização padrão',
                    );
                  },
                  child: Text(_centerStageEnabled ? '✓ Centralizado' : '↔ Centralizar'),
                ),
                if (Platform.isMacOS && _cameraActive && _screenShareMode) ...[
                  const SizedBox(height: 6),
                  OutlinedButton(
                    onPressed: _toggleEqualSplit,
                    child: Text(_equalSplit ? '✓ 50/50' : '⚖️ 50/50'),
                  ),
                ],
              ],
              const SizedBox(height: 6),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: _multicamArmed ? Colors.tealAccent : null,
                ),
                onPressed: _toggleMulticamArm,
                child: Text(_multicamArmed ? '🎬 Sync: ON' : '🎬 Sync Cenas'),
              ),
              if (_multicamArmed) ...[
                const SizedBox(height: 6),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: _activeScene == 'mac'
                        ? const Color(0xFF2563EB)
                        : const Color(0xFF059669),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: _switchActiveScene,
                  child: Text(_activeScene == 'mac' ? '🔄 Cena: Mac' : '🔄 Cena: iPhone'),
                ),
                if (Platform.isMacOS) ...[
                  const SizedBox(height: 6),
                  OutlinedButton(
                    onPressed: _compileMulticamOnServer,
                    child: const Text('🎞 Compilar'),
                  ),
                ],
              ],
              const SizedBox(height: 6),
              OutlinedButton(
                onPressed: _openScriptModal,
                child: const Text('✏️ Roteiro'),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                onPressed: _resetScroll,
                child: const Text('↺ Início'),
              ),
              if (_cameraOpen) ...[
                const SizedBox(height: 6),
                OutlinedButton(
                  onPressed: _openEffectsSheet,
                  child: const Text('✨ Efeitos'),
                ),
                const SizedBox(height: 6),
                OutlinedButton(
                  onPressed: () => setState(() => _cleanMode = true),
                  child: const Text('⤢ Tela Limpa'),
                ),
              ],
              const SizedBox(height: 6),
              OutlinedButton(
                onPressed: () => _openSettingsSheet(),
                child: const Text('⚙ Ajustes'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openSettingsSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                child: Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xCC111318),
                    border: Border.all(color: Colors.white24),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                  ),
                  child: _buildFullControlsPanel(onUpdate: () => setSheetState(() {})),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildMinimalBar() {
    final mm = (_recSeconds ~/ 60).toString().padLeft(2, '0');
    final ss = (_recSeconds % 60).toString().padLeft(2, '0');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xCC111318),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FilledButton(
            onPressed: () => _sendPatch({'playing': !_playing}),
            child: Text(_playing ? '⏸' : '▶'),
          ),
          const SizedBox(width: 8),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: _recording ? Colors.red : const Color(0xFFDC2626),
              foregroundColor: Colors.white,
            ),
            onPressed: _toggleRecording,
            child: Text(_recording ? '■ $mm:$ss' : '● Gravar'),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () => setState(() => _cleanMode = false),
            child: const Text('⚙ Ajustes'),
          ),
        ],
      ),
    );
  }

  Widget _buildFullControlsPanel({VoidCallback? onUpdate}) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 740),
      padding: const EdgeInsets.all(8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Velocidade: ${_speed.round()}', style: const TextStyle(fontSize: 12)),
                    Slider(
                      value: _speed,
                      min: 10,
                      max: 140,
                      onChanged: (v) {
                        _sendPatch({'speed': v});
                        onUpdate?.call();
                      },
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Fonte: ${_fontSize.round()}px', style: const TextStyle(fontSize: 12)),
                    Slider(
                      value: _fontSize,
                      min: 20,
                      max: 68,
                      onChanged: (v) {
                        _sendPatch({'fontSize': v});
                        onUpdate?.call();
                      },
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Largura: ${_textWidth.round()}px', style: const TextStyle(fontSize: 12)),
                    Slider(
                      value: _textWidth,
                      min: 200,
                      max: 900,
                      onChanged: (v) {
                        _sendPatch({'textWidth': v});
                        onUpdate?.call();
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              FilterChip(
                label: const Text('Espelhar'),
                selected: _mirror,
                onSelected: (v) {
                  _sendPatch({'mirror': v});
                  onUpdate?.call();
                },
              ),
              FilterChip(
                label: Text(_containFit ? 'Enquadrar Inteiro' : 'Preencher Tela'),
                selected: _containFit,
                onSelected: (v) async {
                  setState(() => _containFit = v);
                  onUpdate?.call();
                  if (_cameraOpen) {
                    await _camChannel.invokeMethod('setFitMode', {'contain': v});
                  }
                },
              ),
              if (Platform.isIOS)
                FilterChip(
                  label: Text(_useFrontCamera ? 'Câmera Frontal' : 'Câmera Traseira'),
                  selected: _useFrontCamera,
                  onSelected: (v) async {
                    setState(() => _useFrontCamera = v);
                    onUpdate?.call();
                    if (_cameraOpen) {
                      await _camChannel.invokeMethod('startCamera', {'useFront': v});
                    }
                  },
                ),
              FilterChip(
                label: const Text('Cortar Silêncio (Servidor)'),
                selected: _trimSilenceOnServer,
                onSelected: (v) {
                  setState(() => _trimSilenceOnServer = v);
                  onUpdate?.call();
                },
              ),
            ],
          ),
          if (Platform.isIOS && _cameraOpen)
            Row(
              children: [
                Text('Zoom: ${_cameraZoom.toStringAsFixed(1)}x', style: const TextStyle(fontSize: 12)),
                Expanded(
                  child: Slider(
                    value: _cameraZoom,
                    min: 1.0,
                    max: 3.0,
                    onChanged: (v) async {
                      setState(() => _cameraZoom = v);
                      onUpdate?.call();
                      await _camChannel.invokeMethod('setZoom', {'zoom': v});
                    },
                  ),
                ),
                Text('Luz: ${_exposureBias >= 0 ? '+' : ''}${_exposureBias.toStringAsFixed(1)}', style: const TextStyle(fontSize: 12)),
                Expanded(
                  child: Slider(
                    value: _exposureBias,
                    min: -2.0,
                    max: 2.0,
                    onChanged: (v) async {
                      setState(() => _exposureBias = v);
                      onUpdate?.call();
                      await _camChannel.invokeMethod('setExposureBias', {'bias': v});
                    },
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  // ---------------- Remote Control View (Mac -> iPhone) ----------------
  Widget _buildRemoteView() {
    final words = _script.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    final secs = ((words / 130) * 60).round();

    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        if (event.logicalKey == LogicalKeyboardKey.space) {
          _sendPatch({'playing': !_playing});
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
          _sendPatch({'speed': (_speed + 5).clamp(10, 140)});
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
          _sendPatch({'speed': (_speed - 5).clamp(10, 140)});
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
            event.logicalKey == LogicalKeyboardKey.pageUp) {
          _sendCommand('scroll_delta', value: -140);
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowRight ||
            event.logicalKey == LogicalKeyboardKey.pageDown) {
          _sendCommand('scroll_delta', value: 140);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Card(
                  color: const Color(0xFF111318),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'Controle Remoto (Mac → iPhone)',
                              style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                            ),
                            Text(
                              '$_presenceCount dispositivo(s) na sala',
                              style: const TextStyle(color: Colors.greenAccent, fontSize: 13),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              flex: 2,
                              child: TextField(
                                controller: _hostController,
                                decoration: const InputDecoration(
                                  labelText: 'Servidor (IP:Porta)',
                                  border: OutlineInputBorder(),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: TextField(
                                controller: _roomController,
                                decoration: const InputDecoration(
                                  labelText: 'Sala',
                                  border: OutlineInputBorder(),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            FilledButton(
                              onPressed: () {
                                setState(() {
                                  _serverHost = _hostController.text.trim();
                                  _roomCode = _roomController.text.trim().toUpperCase();
                                });
                                _connectWS();
                              },
                              child: const Text('Conectar'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 10,
                          runSpacing: 10,
                          children: [
                            FilledButton(
                              onPressed: () => _sendPatch({'playing': !_playing}),
                              child: Text(_playing ? '⏸ Pausar no iPhone' : '▶ Iniciar no iPhone'),
                            ),
                            OutlinedButton(
                              onPressed: _resetScroll,
                              child: const Text('↺ Voltar ao Início'),
                            ),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: const Color(0xFFDC2626),
                                foregroundColor: Colors.white,
                              ),
                              onPressed: () => _sendCommand('toggle_record'),
                              child: const Text('● Gravar / Parar no iPhone'),
                            ),
                            OutlinedButton(
                              onPressed: () => _sendCommand('scroll_delta', value: -140),
                              child: const Text('▲ Subir texto (←)'),
                            ),
                            OutlinedButton(
                              onPressed: () => _sendCommand('scroll_delta', value: 140),
                              child: const Text('▼ Descer texto (→)'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Listener(
                          onPointerSignal: (event) {
                            if (event is PointerScrollEvent) {
                              _sendCommand('scroll_delta',
                                  value: event.scrollDelta.dy * _trackpadSensitivity);
                            }
                          },
                          child: GestureDetector(
                            onVerticalDragUpdate: (details) {
                              _sendCommand('scroll_delta',
                                  value: -details.delta.dy * (_trackpadSensitivity * 1.3));
                            },
                            child: Container(
                              height: 92,
                              width: double.infinity,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: const Color(0xFF1A1D24),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: Colors.blueAccent.withValues(alpha: 0.45)),
                              ),
                              child: const Text(
                                '🖱️ Área Trackpad: deslize 2 dedos para cima/baixo para rolar suavemente no iPhone',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: Colors.white70, fontSize: 13),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text('Sensibilidade Trackpad: ${_trackpadSensitivity.toStringAsFixed(1)}x'),
                        Slider(
                          value: _trackpadSensitivity,
                          min: 1.0,
                          max: 8.0,
                          onChanged: (v) => setState(() => _trackpadSensitivity = v),
                        ),
                        const SizedBox(height: 12),
                        Text('Posição Manual do Texto: ${(_manualScrollRatio * 100).round()}%'),
                        Slider(
                          value: _manualScrollRatio,
                          min: 0.0,
                          max: 1.0,
                          onChanged: (v) {
                            setState(() => _manualScrollRatio = v);
                            _sendCommand('scroll_to_ratio', value: v);
                          },
                        ),
                        Text('Velocidade: ${_speed.round()} px/s'),
                        Slider(
                          value: _speed,
                          min: 10,
                          max: 140,
                          onChanged: (v) => _sendPatch({'speed': v}),
                        ),
                        Text('Tamanho da Fonte: ${_fontSize.round()} px'),
                        Slider(
                          value: _fontSize,
                          min: 20,
                          max: 68,
                          onChanged: (v) => _sendPatch({'fontSize': v}),
                        ),
                        Text('Largura do Texto (estreitar/alargar): ${_textWidth.round()} px'),
                        Slider(
                          value: _textWidth,
                          min: 200,
                          max: 900,
                          onChanged: (v) => _sendPatch({'textWidth': v}),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Card(
                  color: const Color(0xFF111318),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'Roteiro (sincroniza ao vivo)',
                              style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                            ),
                            Text('$words palavras • ~${secs}s'),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: _scriptController,
                          maxLines: 10,
                          onChanged: (val) => _sendPatch({'script': val}),
                          decoration: const InputDecoration(
                            hintText: 'Cole seu roteiro aqui...',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
