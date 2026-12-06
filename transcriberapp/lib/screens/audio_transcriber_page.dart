import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:mime/mime.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:record/record.dart';
import 'package:path/path.dart' as p;

import '../models/app_state.dart';
import '../services/api_key_manager.dart';
import '../services/gemini_service.dart';
import '../services/theme_service.dart';
import '../widgets/initial_view.dart';
import '../widgets/loading_view.dart';
import '../widgets/success_view.dart';
import '../widgets/error_view.dart';
import '../widgets/recording_view.dart';
import 'history_page.dart';
import 'onboarding_screen.dart';
import '../models/transcription_record.dart';
import '../services/database_service.dart';
import '../services/network_helper.dart';

class AudioTranscriberPage extends StatefulWidget {
  const AudioTranscriberPage({super.key});

  @override
  State<AudioTranscriberPage> createState() => _AudioTranscriberPageState();
}

class _AudioTranscriberPageState extends State<AudioTranscriberPage> {
  final GeminiService _geminiService = GeminiService();
  final ApiKeyManager _keyManager = ApiKeyManager();
  final AudioRecorder _audioRecorder = AudioRecorder();

  AppState _appState = AppState.initial;

  // Results list to show in SuccessView
  final List<TranscriptionRecord> _completedResults = [];

  String? _errorMessage;
  String _statusMessage = "";

  String? _recordingPath;
  Timer? _recordingTimer;
  int _recordingDuration = 0;
  StreamSubscription<List<SharedMediaFile>>? _mediaStreamSub;

  @override
  void initState() {
    super.initState();
    _initSharingListener();
  }

  void _initSharingListener() {
    _mediaStreamSub = ReceiveSharingIntent.instance.getMediaStream().listen((
      List<SharedMediaFile> value,
    ) {
      if (value.isNotEmpty) _processFiles(value);
    });

    ReceiveSharingIntent.instance.getInitialMedia().then((
      List<SharedMediaFile> value,
    ) {
      if (value.isNotEmpty) _processFiles(value);
    });
  }

  static const Set<String> _supportedAudioExtensions = {
    '.opus',
    '.m4a',
    '.mp3',
    '.wav',
    '.ogg',
    '.oga',
    '.aac',
    '.flac',
    '.amr',
    '.wma',
  };

  bool _isAudioFile(String path) {
    final ext = p.extension(path).toLowerCase();
    if (_supportedAudioExtensions.contains(ext)) {
      return true;
    }
    final mime = lookupMimeType(path);
    return mime != null && mime.startsWith('audio/');
  }

  // --- PROCESSING LOGIC ---
  Future<void> _processFiles(
    List<SharedMediaFile> files, {
    bool deleteSourceAfterSave = false,
  }) async {
    final audioFiles = files.where((f) => _isAudioFile(f.path)).toList();

    if (audioFiles.isEmpty) {
      _showError("Only audio files (.opus, .m4a, .mp3, etc.) are supported.");
      return;
    }

    setState(() {
      _completedResults.clear();
      _appState = AppState.transcribing;
    });

    try {
      if (!await NetworkHelper.hasInternetConnection()) {
        throw Exception("No Internet Connection");
      }

      for (int i = 0; i < audioFiles.length; i++) {
        File file = File(audioFiles[i].path);
        String fileName = file.path.split('/').last;

        setState(() {
          _statusMessage =
              "Processing ${i + 1} of ${audioFiles.length}...\n$fileName";
        });

        // 1. Transcribe
        final transcription = await _geminiService.transcribeAudio(file);

        // 2. Save Permanently
        final safeName = "${DateTime.now().millisecondsSinceEpoch}_$fileName";
        final permanentPath = await _saveAudioPermanently(file, safeName);

        // Clean up temporary live-recording cache file once safely copied
        if (deleteSourceAfterSave && await file.exists()) {
          await file.delete();
        }

        // 3. Create Record
        final record = TranscriptionRecord(
          fileName: fileName,
          filePath: permanentPath,
          transcription: transcription,
          dateCreated: DateTime.now(),
          isAccidental: false,
        );

        // 4. Save to DB & List
        await DatabaseService.instance.create(record);
        _completedResults.add(record);
      }

      setState(() {
        _appState = AppState.success;
        _statusMessage = "";
      });
    } catch (e) {
      debugPrint("Error processing files: $e");
      if (_completedResults.isNotEmpty) {
        setState(() => _appState = AppState.success);
      } else {
        _showError("Processing failed: $e");
      }
    }
  }

  Future<String> _saveAudioPermanently(File tempFile, String fileName) async {
    final appDir = await getApplicationDocumentsDirectory();
    final newPath = p.join(appDir.path, 'recordings', fileName);
    final savedFile = File(newPath);

    if (!await savedFile.parent.exists()) {
      await savedFile.parent.create(recursive: true);
    }

    await tempFile.copy(newPath);
    return newPath;
  }

  // --- RECORDING LOGIC ---
  Future<void> _startLiveRecording() async {
    final status = await Permission.microphone.request();
    if (!status.isGranted) {
      _showError("Microphone permission required");
      return;
    }
    try {
      final directory = await getTemporaryDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      _recordingPath = '${directory.path}/recording_$timestamp.m4a';

      await _audioRecorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 48000,
          sampleRate: 24000,
        ),
        path: _recordingPath!,
      );

      setState(() {
        _appState = AppState.liveRecording;
        _recordingDuration = 0;
      });

      _recordingTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        setState(() => _recordingDuration++);
      });
    } catch (e) {
      _showError("Start recording failed: $e");
    }
  }

  Future<void> _stopLiveRecording() async {
    _recordingTimer?.cancel();
    _recordingTimer = null;
    final path = await _audioRecorder.stop();

    if (path != null) {
      _processFiles([
        SharedMediaFile(path: path, type: SharedMediaType.file),
      ], deleteSourceAfterSave: true);
    }
  }

  void _showError(String msg) {
    setState(() {
      _errorMessage = msg;
      _appState = AppState.error;
    });
  }

  void _resetApp() {
    setState(() {
      _appState = AppState.initial;
      _completedResults.clear();
      _errorMessage = null;
    });
  }

  @override
  void dispose() {
    _mediaStreamSub?.cancel();
    _recordingTimer?.cancel();
    _audioRecorder.dispose();
    super.dispose();
  }

  Future<void> _showUpdateApiKeyDialog() async {
    final updated = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _UpdateApiKeyDialog(keyManager: _keyManager),
    );

    if (updated == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('API Key updated successfully')),
      );
    }
  }

  Future<void> _confirmResetApiKey() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Reset API Key?'),
        content: const Text(
          'This removes your saved Gemini API Key from secure storage and returns to setup. Your saved transcriptions stay intact.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            child: const Text('Reset', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await _keyManager.deleteKey();
      if (!mounted) return;
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (context) => const OnboardingScreen()),
        (route) => false,
      );
    }
  }

  void _showPrivacyInfoDialog() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Data & Privacy'),
        content: const Text(
          '• Serverless BYOK: Your API key is encrypted on-device using Android Keystore.\n'
          '• Audio Processing: Audio you record or share is sent directly from your device to Google Gemini API for transcription.\n'
          '• Local History: Copies of transcribed audio and text are stored privately on your phone until you delete them.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        title: const Text(
          'Audio Transcriber',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          // Override the global 22px AppBar title to fit on OPPO A31's
          // 720px screen alongside two action icons without truncating.
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.2,
          ),
        ),
        centerTitle: true,
        backgroundColor: Colors.transparent,
        elevation: 0,
        actions: [
          IconButton(
            icon: Icon(
              Icons.history_rounded,
              color: Theme.of(context).iconTheme.color,
            ),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const HistoryPage()),
            ),
          ),
          PopupMenuButton<String>(
            icon: Icon(
              Icons.more_vert_rounded,
              color: Theme.of(context).iconTheme.color,
            ),
            onSelected: (value) {
              switch (value) {
                case 'theme':
                  ThemeService.instance.toggleTheme();
                case 'update_key':
                  _showUpdateApiKeyDialog();
                case 'reset_key':
                  _confirmResetApiKey();
                case 'privacy':
                  _showPrivacyInfoDialog();
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'theme',
                child: Row(
                  children: [
                    Icon(
                      isDark
                          ? Icons.light_mode_rounded
                          : Icons.dark_mode_rounded,
                      size: 20,
                    ),
                    const SizedBox(width: 12),
                    Text(isDark ? 'Light Mode' : 'Dark Mode'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'update_key',
                child: Row(
                  children: [
                    Icon(Icons.vpn_key_outlined, size: 20),
                    SizedBox(width: 12),
                    Text('Update API Key'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'reset_key',
                child: Row(
                  children: [
                    Icon(
                      Icons.delete_outline_rounded,
                      size: 20,
                      color: Colors.redAccent,
                    ),
                    SizedBox(width: 12),
                    Text('Reset API Key'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'privacy',
                child: Row(
                  children: [
                    Icon(Icons.privacy_tip_outlined, size: 20),
                    SizedBox(width: 12),
                    Text('Data & Privacy'),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: _buildStatusUI(),
          ),
        ),
      ),
    );
  }

  Widget _buildStatusUI() {
    switch (_appState) {
      case AppState.initial:
        return InitialView(onStartRecording: _startLiveRecording);

      case AppState.transcribing:
      case AppState.liveTranscribing:
        return LoadingView(statusMessage: _statusMessage);

      case AppState.success:
        return SuccessView(results: _completedResults, onReset: _resetApp);

      case AppState.error:
        return ErrorView(
          errorMessage: _errorMessage,
          isAccidental: false,
          onRetry: _resetApp,
        );

      case AppState.liveRecording:
        return RecordingView(
          duration: _recordingDuration,
          onStopRecording: _stopLiveRecording,
        );

      default:
        return Container();
    }
  }
}

class _UpdateApiKeyDialog extends StatefulWidget {
  final ApiKeyManager keyManager;
  const _UpdateApiKeyDialog({required this.keyManager});

  @override
  State<_UpdateApiKeyDialog> createState() => _UpdateApiKeyDialogState();
}

class _UpdateApiKeyDialogState extends State<_UpdateApiKeyDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _errorText;
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final newKey = _controller.text.trim();
    if (newKey.length < 10) {
      setState(() => _errorText = 'Please enter a valid Gemini API Key');
      return;
    }
    setState(() {
      _saving = true;
      _errorText = null;
    });
    await widget.keyManager.saveApiKey(newKey);
    if (mounted) {
      Navigator.pop(context, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Update Gemini API Key'),
      content: TextField(
        controller: _controller,
        obscureText: true,
        decoration: InputDecoration(
          labelText: 'New Gemini API Key',
          hintText: 'Paste your Gemini API key',
          errorText: _errorText,
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}
