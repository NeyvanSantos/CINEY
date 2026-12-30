import 'dart:async';
import 'dart:convert';
import '../../../core/widgets/focusable_surface.dart';

import 'package:chewie/chewie.dart';
import '../../../core/platform/app_platform_services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import '../../../core/config/app_environment.dart';
import '../../../core/config/theme/app_colors.dart';
import '../../../core/config/theme/app_typography.dart';
import '../../../core/localization/app_localization.dart';
import '../../../core/services/app_logger.dart';
import '../../../plugin_engine/models/content_item.dart';
import '../../../plugin_engine/manager/plugin_manager.dart';
import '../../../plugin_engine/models/stream_source.dart';
import '../../../plugin_engine/runtime/stream_resolver.dart';
import '../../../plugin_engine/runtime/tmdb_service.dart';
import '../tv/tv_embed_player.dart';
import '../tv/tv_engine_client.dart';
import '../tv/tv_source_policy.dart';
import '../services/embed_playback_session.dart';
import '../services/embed_navigation.dart';
import '../services/embed_document.dart';
import '../services/episode_sequence.dart';
import '../services/watch_history_repository.dart';
import '../services/tv_cast_service.dart';
import '../services/castlite_bridge_service.dart';
import '../services/cast_media_candidate.dart';
import 'widgets/cast_control_sheet.dart';
import '../../auth/services/account_repository.dart';
import '../../profile/services/playback_preferences.dart';

enum VideoQuality {
  auto('Automática', 'Adapta à conexão', Icons.auto_awesome_rounded),
  fhd('1080p FHD', 'Alta definição máxima', Icons.hd_rounded),
  hd('720p HD', 'Equilibrado e rápido', Icons.high_quality_rounded),
  sd('480p SD', 'Economia de dados', Icons.sd_rounded);

  final String label;
  final String description;
  final IconData icon;
  const VideoQuality(this.label, this.description, this.icon);
}

enum AudioTrack {
  ptBrDubbed('Português (Dublado)', 'Áudio em Português Brasil', '🇧🇷'),
  ptBrSubtitled(
    'Português (Legendado)',
    'Áudio original com legenda PT-BR',
    '💬',
  ),
  original('Original', 'Áudio original sem modificações', '🌐'),
  english('Inglês (Original)', 'Áudio em Inglês', '🇺🇸');

  final String label;
  final String description;
  final String flag;
  const AudioTrack(this.label, this.description, this.flag);
}

enum SubtitleOption {
  off('Desativadas', 'Nenhuma legenda visível', Icons.subtitles_off_rounded),
  ptBr(
    'Português (BR)',
    'Legendas em Português do Brasil',
    Icons.subtitles_rounded,
  ),
  english('Inglês (EN)', 'Legendas em Inglês', Icons.subtitles_rounded),
  spanish('Espanhol (ES)', 'Legendas em Espanhol', Icons.subtitles_rounded);

  final String label;
  final String description;
  final IconData icon;
  const SubtitleOption(this.label, this.description, this.icon);
}

enum AspectRatioMode {
  standard('16:9 Padrão', 16 / 9),
  fitScreen('Ajustar à Tela', null),
  fill('Preencher Tela', null);

  final String label;
  final double? ratio;
  const AspectRatioMode(this.label, this.ratio);
}

class PlayerScreen extends ConsumerStatefulWidget {
  final String contentId;
  final String pluginId;
  final String title;
  final String? contentTitle;
  final String posterUrl;
  final String mediaType;
  final int resumePositionMs;
  final int? season;
  final int? episode;
  final bool isTv;

  const PlayerScreen({
    super.key,
    required this.contentId,
    required this.pluginId,
    required this.title,
    this.contentTitle,
    this.posterUrl = '',
    this.mediaType = 'movie',
    this.resumePositionMs = 0,
    this.initialServer,
    this.season,
    this.episode,
    this.isTv = false,
    this.initialSourceIndex,
  });

  /// Null restores the saved provider; an explicit selection overrides it.
  final int? initialSourceIndex;
  final String? initialServer;

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const _tvPointerChannel = MethodChannel(
    'com.cinemax.cinemax/tv_pointer',
  );

  // Player nativo
  VideoPlayerController? _videoPlayerController;
  ChewieController? _chewieController;

  // WebView (Embed Sources)
  WebViewController? _webViewController;
  EmbedPlaybackSession? _embedSession;

  // TV embeds keep the provider's original iframe and controls.
  StreamSource? _tvEmbedSource;
  int _tvEmbedGeneration = 0;

  final FocusNode _playerFocusNode = FocusNode(
    debugLabel: 'Native player media controls',
  );
  final FocusNode _tvPointerFocusNode = FocusNode(
    debugLabel: 'TV embed virtual pointer',
  );
  Offset? _tvPointerPosition;
  bool _tvPointerEnabled = false;
  late Future<void> _watchHistoryStarted;
  late WatchHistoryRepository _historyRepository;
  DateTime _lastWatchProgressSave = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _historyWrites = Future.value();
  late int? _season;
  late int? _episode;
  late String _title;
  late int _resumePositionMs;
  int _resumeDurationMs = 0;
  bool _resumePending = false;
  bool _closingPlayer = false;
  bool _allowExit = false;
  bool _appInBackground = false;
  bool _dedicatedTvActive = false;
  Completer<void>? _progressSample;
  String? _progressRequestId;
  int _progressRequestSequence = 0;
  Future<void>? _checkpointInFlight;
  late EpisodeSequence _episodeSequence;
  Future<void>? _nextEpisodeRequest;
  EpisodeTarget? _nextEpisode;
  bool _nextEpisodeLoading = false;
  bool _nextEpisodeFailed = false;
  bool _advancingEpisode = false;
  bool _completionHandled = false;
  bool _autoPlayNextEpisode = true;
  int _streamRequest = 0;
  int? _observedWebViewId;
  final _nextEpisodeFocusNode = FocusNode(debugLabel: 'Next episode');
  final _nextEpisodeButtonKey = GlobalKey();

  bool get _hasEpisode => _season != null && _episode != null;

  bool get _isNearEpisodeEnd {
    if (_isLoading || _resumePending || _errorMessage != null) return false;
    final durationMs = _totalDuration.inMilliseconds;
    final positionMs = _currentPosition.inMilliseconds;
    if (durationMs <= 0 || positionMs <= 0 || positionMs > durationMs) {
      return false;
    }
    // No credits timestamp is provided by the sources. Estimate the closing
    // credits using the last 10% of playback, capped at two minutes.
    final windowMs = (durationMs ~/ 10).clamp(
      1,
      const Duration(minutes: 2).inMilliseconds,
    );
    return positionMs >= durationMs - windowMs;
  }

  // Lista de fontes e estado
  List<StreamSource> _sources = [];
  int _currentSourceIndex = 0;
  final Set<int> _attemptedSources = {};
  String? _savedServer;
  // Keep the old media's provider until its pending progress has been captured.
  String? _playbackServer;
  bool _isLoading = true;
  String? _errorMessage;

  // Estado de Reprodução Sincronizado
  bool _isPlaying = true;
  Duration _currentPosition = Duration.zero;
  Duration _totalDuration = Duration.zero;
  bool _isDraggingSlider = false;
  double _dragSliderValue = 0.0;
  bool _showDoubleTapForward = false;
  bool _showDoubleTapRewind = false;
  Timer? _nativeProgressTimer;

  // Transmissão direta (CastLite headless + CiNey TV)
  CastMediaCandidate? _observedCastMedia;
  String? _castUserAgent;
  final ValueNotifier<bool> _castMediaReady = ValueNotifier<bool>(false);
  final ValueNotifier<List<CastDeviceInfo>> _castDevices =
      ValueNotifier<List<CastDeviceInfo>>(const []);
  final ValueNotifier<Map<String, dynamic>> _castState =
      ValueNotifier<Map<String, dynamic>>(const {'state': 'idle'});
  StreamSubscription<List<CastDeviceInfo>>? _castDevicesSub;
  StreamSubscription<Map<String, dynamic>>? _castStateSub;
  bool _castDiscoveryStarted = false;

  // Controles e Customizações
  bool _controlsVisible = true;
  bool _isScreenLocked = false;
  bool _autoHideControls = true;
  bool _resumePlayback = true;
  bool _landscapeOnMobile = true;
  Timer? _hideControlsTimer;

  // Configurações Selecionadas
  AspectRatioMode _selectedAspectRatio = AspectRatioMode.standard;

  @override
  void initState() {
    super.initState();
    if (widget.isTv) {
      // Evict reusable artwork; live images remain owned by their widgets.
      PaintingBinding.instance.imageCache.clear();
    }
    _season = widget.season;
    _episode = widget.episode;
    _title = widget.title;
    _resumePositionMs = widget.resumePositionMs;
    _historyRepository = ref.read(watchHistoryRepositoryProvider);
    final manager = ref.read(pluginManagerProvider.notifier);
    final catalogId = StreamResolverService.catalogIdFor(widget.contentId);
    _episodeSequence = EpisodeSequence(
      loadDetail: () => catalogId.startsWith('tmdb_')
          ? TmdbService.getDetail(catalogId, widget.pluginId)
          : manager.getDetail(catalogId, widget.pluginId),
      loadEpisodes: (season) => catalogId.startsWith('tmdb_')
          ? TmdbService.getEpisodes(
              catalogId,
              season,
              pluginId: widget.pluginId,
            )
          : manager.getEpisodes(catalogId, widget.pluginId, season),
    );
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    WidgetsBinding.instance.addObserver(this);
    _watchHistoryStarted = _prepareWatchHistory();
    unawaited(_loadPlaybackPreferences());
    if (_hasEpisode) unawaited(_refreshNextEpisode());
    if (!widget.isTv) unawaited(_initDirectCasting());
  }

  Future<void> _initDirectCasting() async {
    final controller = AppPlatformServices.current.directCasting;
    if (controller == null) return;
    try {
      if (!await controller.isAvailable() || !mounted) return;
      _castDevicesSub?.cancel();
      _castDevicesSub = controller.devices.listen(
        (devices) {
          if (mounted) _castDevices.value = devices;
        },
        onError: (_) {},
      );
      _castStateSub?.cancel();
      _castStateSub = controller.states.listen(
        (state) {
          if (mounted) _castState.value = state;
        },
        onError: (_) {},
      );
      _castDiscoveryStarted = true;
      final initialDevices = await controller.startDiscovery();
      final initialState = await controller.getState();
      if (!mounted) return;
      if (initialDevices.isNotEmpty) _castDevices.value = initialDevices;
      _castState.value = initialState;
    } catch (error) {
      AppLogger.warn(
        'Descoberta antecipada de TVs indisponível (${error.runtimeType}).',
        tag: 'CAST',
      );
    }
  }

  Future<void> _loadPlaybackPreferences() async {
    PlaybackPreferences preferences;
    try {
      preferences = await ref.read(playbackPreferencesProvider.future);
    } catch (error) {
      AppLogger.warn(
        'Preferências de reprodução indisponíveis (${error.runtimeType}); usando padrões.',
        tag: 'PLAYER',
      );
      preferences = PlaybackPreferences.defaults;
    }
    if (!mounted) return;

    _autoHideControls = preferences.autoHideControls;
    _resumePlayback = preferences.resumePlayback;
    _landscapeOnMobile = preferences.landscapeOnMobile;
    _autoPlayNextEpisode = preferences.autoPlayNextEpisode;
    await _watchHistoryStarted;
    if (!mounted) return;
    SystemChrome.setPreferredOrientations(
      widget.isTv || _landscapeOnMobile
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
    _startHideControlsTimer();
    await _loadStreams();
  }

  ContentItem get _watchHistoryItem => ContentItem(
    id: widget.contentId,
    title: widget.contentTitle ?? widget.title,
    posterUrl: widget.posterUrl,
    type: ContentType.fromString(widget.mediaType),
    pluginId: widget.pluginId,
  );

  Future<void> _markWatchHistoryStarted({String? server}) async {
    final repository = _historyRepository;
    await repository.markStarted(
      _watchHistoryItem,
      season: _season,
      episode: _episode,
      server: server ?? _playbackServer,
    );
    if (mounted) ref.invalidate(watchHistoryProvider);
  }

  Future<void> _recordSelectedServer(String server) async {
    final started = _watchHistoryStarted;
    final write = _historyWrites.then((_) async {
      await started;
      await _markWatchHistoryStarted(server: server);
    });
    _historyWrites = write.catchError((Object error) {
      AppLogger.warn(
        'Falha ao salvar o servidor selecionado: $error',
        tag: 'PLAYER',
      );
    });
    await _historyWrites;
  }

  Future<void> _prepareWatchHistory() async {
    try {
      final previous = await _historyRepository.findProgress(
        _watchHistoryItem,
        season: _season,
        episode: _episode,
      );
      if (previous != null) {
        _resumePositionMs = previous.position.inMilliseconds;
        _resumeDurationMs = previous.duration.inMilliseconds;
        _savedServer = previous.server;
      }
      await _markWatchHistoryStarted();
    } catch (error) {
      AppLogger.warn('Histórico indisponível: $error', tag: 'PLAYER');
    }
  }

  Future<void> _saveWatchProgress({
    required Duration position,
    required Duration duration,
    bool force = false,
    bool completed = false,
  }) async {
    if (_resumePending ||
        position < Duration.zero ||
        duration <= Duration.zero) {
      return;
    }
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastWatchProgressSave) < const Duration(seconds: 2)) {
      return;
    }
    _lastWatchProgressSave = now;

    final repository = _historyRepository;
    final item = _watchHistoryItem;
    final season = _season;
    final episode = _episode;
    final server = _playbackServer;
    final started = _watchHistoryStarted;
    // Capture the episode before awaiting and serialize writes across transitions.
    final write = _historyWrites.then((_) async {
      await started;
      await repository.saveProgress(
        item,
        position: position,
        duration: duration,
        completed: completed,
        season: season,
        episode: episode,
        server: server,
      );
    });
    _historyWrites = write.catchError((Object error) {
      AppLogger.warn('Falha ao salvar progresso: $error', tag: 'PLAYER');
    });
    await _historyWrites;
    if (mounted) ref.invalidate(watchHistoryProvider);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInBackground = state != AppLifecycleState.resumed;
    if (_dedicatedTvActive) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_checkpointPlayback(pause: true));
    }
  }

  Future<void> _checkpointPlayback({bool pause = false}) {
    final ongoing = _checkpointInFlight;
    if (ongoing != null) return ongoing;
    final request = _capturePlaybackProgress(pause: pause);
    _checkpointInFlight = request;
    return request.whenComplete(() => _checkpointInFlight = null);
  }

  Future<void> _capturePlaybackProgress({bool pause = false}) async {
    try {
      final native = _videoPlayerController;
      if (native?.value.isInitialized == true) {
        if (pause) await native!.pause().timeout(const Duration(seconds: 1));
        final position =
            await native!.position.timeout(const Duration(seconds: 1)) ??
            native.value.position;
        if (_videoPlayerController != native) return;
        native.value = native.value.copyWith(position: position);
        await _saveWatchProgress(
          position: position,
          duration: native.value.duration,
          completed: native.value.isCompleted,
          force: true,
        );
      } else {
        final controller = _webViewController;
        final session = _embedSession;
        if (controller == null || session == null) return;
        final sample = Completer<void>();
        final requestId = '${++_progressRequestSequence}';
        _progressSample = sample;
        _progressRequestId = requestId;
        final command = jsonEncode({
          'event': 'ciney:progress',
          'requestId': requestId,
          'pause': pause,
        });
        await controller
            .runJavaScript(
              'window.__cineyRequestProgress && window.__cineyRequestProgress($command);',
            )
            .timeout(const Duration(seconds: 1));
        await sample.future.timeout(
          const Duration(milliseconds: 800),
          onTimeout: () {},
        );
        if (_webViewController != controller ||
            !session.ready ||
            session.restoring) {
          return;
        }
        await _saveWatchProgress(
          position: Duration(milliseconds: (session.position * 1000).round()),
          duration: Duration(milliseconds: (session.duration * 1000).round()),
          completed: session.completed,
          force: true,
        );
      }
    } catch (error) {
      AppLogger.warn(
        'Não foi possível consultar a posição atual: $error',
        tag: 'PLAYER',
      );
    } finally {
      _progressRequestId = null;
      _progressSample = null;
    }
  }

  Future<void> _exitPlayer() async {
    if (_closingPlayer) return;
    _closingPlayer = true;
    await _checkpointPlayback(pause: true);
    await _historyWrites;
    if (!mounted) return;
    setState(() => _allowExit = true);
    Navigator.of(context).pop();
  }

  void _startHideControlsTimer() {
    _hideControlsTimer?.cancel();
    final touchEmbed = !widget.isTv && _webViewController != null;
    if (!_autoHideControls && !touchEmbed) return;
    _hideControlsTimer = Timer(Duration(seconds: widget.isTv ? 8 : 4), () {
      if (mounted &&
          _controlsVisible &&
          (touchEmbed || !_isLoading) &&
          !_isDraggingSlider) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _showEmbedControls(PointerUpEvent event) {
    if (widget.isTv || _webViewController == null || _isScreenLocked) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _startHideControlsTimer();
  }

  void _toggleControls() {
    setState(() {
      _controlsVisible = !_controlsVisible;
      if (_controlsVisible) {
        _startHideControlsTimer();
      }
    });
  }

  Future<void> _refreshNextEpisode() {
    final season = _season;
    final episode = _episode;
    if (season == null || episode == null) return Future.value();
    setState(() {
      _nextEpisode = null;
      _nextEpisodeLoading = true;
      _nextEpisodeFailed = false;
    });
    final request = () async {
      try {
        final next = await _episodeSequence
            .next(season, episode)
            .timeout(const Duration(seconds: 20));
        if (!mounted || _season != season || _episode != episode) return;
        setState(() => _nextEpisode = next);
      } catch (error) {
        if (!mounted || _season != season || _episode != episode) return;
        AppLogger.warn(
          'Lista do próximo episódio indisponível: $error',
          tag: 'EPISODES',
        );
        setState(() => _nextEpisodeFailed = true);
      } finally {
        if (mounted && _season == season && _episode == episode) {
          setState(() => _nextEpisodeLoading = false);
        }
      }
    }();
    _nextEpisodeRequest = request;
    return request;
  }

  Future<void> _onPlaybackEnded() async {
    if (!_hasEpisode ||
        _completionHandled ||
        _advancingEpisode ||
        _closingPlayer ||
        _appInBackground) {
      return;
    }
    _completionHandled = true;
    _hideControlsTimer?.cancel();
    setState(() => _controlsVisible = true);
    if (_autoPlayNextEpisode) await _advanceEpisode();
  }

  Future<void> _advanceEpisode() async {
    if (!_hasEpisode || _advancingEpisode || _closingPlayer) {
      return;
    }
    setState(() => _advancingEpisode = true);
    try {
      await _nextEpisodeRequest;
      if (!mounted) return;
      if (_nextEpisodeFailed) await _refreshNextEpisode();
      if (!mounted) return;
      final next = _nextEpisode;
      if (next == null) {
        if (_nextEpisodeFailed) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Não foi possível carregar o próximo episódio. Tente novamente.',
              ),
            ),
          );
        }
        return;
      }
      final native = _videoPlayerController?.value;
      final embed = _embedSession;
      final position =
          native?.position ??
          Duration(milliseconds: ((embed?.position ?? 0) * 1000).round());
      final duration =
          native?.duration ??
          Duration(milliseconds: ((embed?.duration ?? 0) * 1000).round());
      // Stop old callbacks before switching the history identity.
      final save = _saveWatchProgress(
        position: position,
        duration: duration,
        force: true,
        completed: native?.isCompleted == true || embed?.completed == true,
      );
      _disposeCurrentPlayer(saveProgress: false);
      await save;
      if (!mounted) return;
      setState(() {
        _season = next.season;
        _episode = next.number;
        _title =
            '${widget.contentTitle ?? _watchHistoryItem.title} • ${next.title}';
        _resumePositionMs = 0;
        _resumeDurationMs = 0;
        _currentPosition = Duration.zero;
        _totalDuration = Duration.zero;
        _completionHandled = false;
        _lastWatchProgressSave = DateTime.fromMillisecondsSinceEpoch(0);
        _isLoading = true;
      });
      _watchHistoryStarted = _markWatchHistoryStarted();
      await _watchHistoryStarted;
      if (!mounted) return;
      unawaited(_refreshNextEpisode());
      await _loadStreams();
    } catch (error, stack) {
      AppLogger.error(
        'Falha ao avançar episódio: $error',
        tag: 'PLAYER',
        stackTrace: stack,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Não foi possível iniciar o próximo episódio. Tente novamente.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _advancingEpisode = false);
    }
  }

  Widget _buildNextEpisodeButton() {
    final next = _nextEpisode;
    final busy = _advancingEpisode || _nextEpisodeLoading;
    return Tooltip(
      message: next == null
          ? 'Recarregar episódios'
          : 'Temporada ${next.season} • Episódio ${next.number}: ${next.title}',
      child: FilledButton.icon(
        key: _nextEpisodeButtonKey,
        focusNode: _nextEpisodeFocusNode,
        style: FilledButton.styleFrom(
          backgroundColor: AppColors.surface,
          foregroundColor: AppColors.primary,
          side: const BorderSide(color: AppColors.primary),
        ),
        onPressed: busy ? null : () => unawaited(_advanceEpisode()),
        icon: busy
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(
                _nextEpisodeFailed
                    ? Icons.refresh_rounded
                    : Icons.skip_next_rounded,
              ),
        label: Text(
          _advancingEpisode
              ? 'Abrindo episódio…'
              : _nextEpisodeLoading
              ? 'Buscando episódio…'
              : _nextEpisodeFailed
              ? 'Recarregar episódios'
              : 'Próximo episódio',
        ),
      ),
    );
  }

  Future<void> _loadStreams() async {
    final request = ++_streamRequest;
    final preferredServer = _sources.isNotEmpty
        ? _sources[_currentSourceIndex].server
        : (widget.initialServer ??
              (widget.initialSourceIndex == null ? _savedServer : null));
    AppLogger.info(
      'Abrindo "$_title" (${widget.contentId}), plugin ${widget.pluginId}.',
      tag: 'PLAYER',
    );
    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _currentSourceIndex = 0;
    });

    try {
      var sources = await ref
          .read(pluginManagerProvider.notifier)
          .getStreams(
            widget.contentId,
            widget.pluginId,
            season: _season,
            episode: _episode,
          );

      if (widget.isTv) {
        final engine = TvEngineClient();
        try {
          sources =
              await engine.resolve(
                widget.contentId,
                season: _season,
                episode: _episode,
              ) ??
              sources;
        } finally {
          engine.close();
        }
      }
      if (!mounted || request != _streamRequest) return;
      if (sources.isEmpty) {
        AppLogger.warn(
          'Nenhum servidor disponível para ${widget.contentId}.',
          tag: 'PLAYER',
        );
        if (mounted) {
          setState(() {
            _isLoading = false;
            _errorMessage = 'Nenhum servidor de vídeo disponível no momento.';
          });
        }
        return;
      }

      // Ordenar fontes por prioridade (menor = melhor servidor)
      sources.sort((a, b) => a.priority.compareTo(b.priority));
      _sources = sources;
      AppLogger.info(
        '${sources.length} servidor(es) disponível(eis).',
        tag: 'PLAYER',
      );
      int startIndex =
          widget.initialSourceIndex ??
          StreamResolverService.automaticSourceIndex(sources) ??
          0;
      if (preferredServer != null) {
        final preferredIndex = sources.indexWhere(
          (source) => source.server == preferredServer,
        );
        if (preferredIndex >= 0) startIndex = preferredIndex;
      }
      if (startIndex < 0 || startIndex >= sources.length) {
        startIndex = 0;
      }
      _currentSourceIndex = startIndex;
      await _initPlayerWithIndex(startIndex);
    } catch (error, stack) {
      AppLogger.error(
        'Falha ao carregar reprodução de ${widget.contentId}: $error',
        tag: 'PLAYER',
        stackTrace: stack,
      );
      if (!mounted || request != _streamRequest) return;
      setState(() {
        _isLoading = false;
        _errorMessage = 'Erro ao carregar servidores: $error';
      });
    }
  }

  Future<void> _initPlayerWithIndex(int index, {bool newAttempt = true}) async {
    if (!mounted) return;
    if (newAttempt) _attemptedSources.clear();
    if (index >= _sources.length) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage =
              'Nenhum servidor disponível conseguiu reproduzir o conteúdo.';
        });
      }
      return;
    }

    final source = _sources[index];
    _attemptedSources.add(index);
    // Preserve the current point when switching servers for the same title.
    final oldNative = _videoPlayerController?.value;
    final oldEmbed = _embedSession;
    if (_resumePlayback && !_resumePending) {
      final position =
          oldNative?.position.inMilliseconds ??
          (oldEmbed?.ready == true ? (oldEmbed!.position * 1000).round() : 0);
      if (position > 0) _resumePositionMs = position;
      final duration =
          oldNative?.duration.inMilliseconds ??
          (oldEmbed?.ready == true ? (oldEmbed!.duration * 1000).round() : 0);
      if (duration > 0) _resumeDurationMs = duration;
    }
    AppLogger.info(
      'Carregando servidor ${index + 1}/${_sources.length}: ${source.server} (${source.isEmbed ? "WebView" : "nativo"}).',
      tag: 'PLAYER',
    );
    setState(() {
      _currentSourceIndex = index;
      _isLoading = true;
      _errorMessage = null;
      _controlsVisible = widget.isTv || !source.isEmbed;
      _currentPosition = Duration.zero;
      _totalDuration = Duration.zero;
      _tvPointerEnabled = false;
      _tvPointerPosition = null;
      _observedCastMedia = null;
    });
    _castMediaReady.value = !source.isEmbed && source.isDirect;
    _tvPointerFocusNode.unfocus();

    _disposeCurrentPlayer();
    _playbackServer = source.server;
    // Persist in order without delaying the TV WebView startup.
    if (widget.isTv) {
      unawaited(_recordSelectedServer(source.server));
    } else {
      await _recordSelectedServer(source.server);
    }
    if (!mounted || _currentSourceIndex != index) return;
    _resumePending = _resumePlayback && _resumePositionMs > 0;

    if (widget.isTv) {
      switch (TvSourcePolicy.classify(source)) {
        case TvSourceKind.embed:
          _playerFocusNode.unfocus();
          setState(() {
            _tvEmbedSource = source;
            _tvEmbedGeneration++;
            _isLoading = false;
          });
          return;
        case TvSourceKind.native:
          await _initNativePlayer(source, index);
          return;
        case TvSourceKind.unsupported:
          setState(() {
            _isLoading = false;
            _errorMessage = 'Fonte incompatível. Escolha outro servidor.';
          });
          return;
      }
    }
    if (source.isEmbed) {
      await _initWebViewPlayer(source);
    } else {
      await _initNativePlayer(source, index);
    }
  }

  Future<void> _initWebViewPlayer(StreamSource source) async {
    _playerFocusNode.unfocus();
    _tvPointerFocusNode.unfocus();
    final controller = WebViewController();
    bool isCurrent() => mounted && _webViewController == controller;
    _webViewController = controller;
    if (widget.isTv) {
      setState(() {
        _tvPointerEnabled = true;
        _tvPointerPosition = null;
      });
    }
    var loggedReady = false;
    var loggedPlaying = false;
    var loggedUnobservable = false;
    final mainPage = Uri.parse(embedDocumentBaseUrl);
    late EmbedPlaybackSession session;
    session = EmbedPlaybackSession(
      onEnded: () {
        if (isCurrent()) unawaited(_onPlaybackEnded());
      },
      onChanged: () {
        if (!isCurrent()) return;
        if (session.ready && !loggedReady) {
          loggedReady = true;
          AppLogger.success(
            'Vídeo carregado em ${source.server}.',
            tag: 'PLAYER',
          );
        }
        if (session.playing && !loggedPlaying) {
          loggedPlaying = true;
          AppLogger.success(
            'Reprodução iniciada em ${source.server}.',
            tag: 'PLAYER',
          );
        }
        if (session.waitExpired && !loggedUnobservable) {
          loggedUnobservable = true;
          AppLogger.warn(
            'O fornecedor ${source.server} usa um player interno sem confirmação de reprodução. Controles do fornecedor disponíveis.',
            tag: 'PLAYER',
          );
        }
        if (widget.isTv &&
            session.playing &&
            _tvPointerEnabled &&
            !_hasEpisode) {
          _tvPointerEnabled = false;
          _tvPointerFocusNode.unfocus();
        }
        final position = Duration(
          milliseconds: (session.position * 1000).round(),
        );
        final duration = Duration(
          milliseconds: (session.duration * 1000).round(),
        );
        final wasPlaying = _isPlaying;
        if (session.ready) _resumePending = session.restoring;
        setState(() {
          _isLoading = !session.ready;
          _currentPosition = position;
          _totalDuration = duration;
          _isPlaying = session.playing;
        });
        if (session.ready) {
          unawaited(
            _saveWatchProgress(
              position: position,
              duration: duration,
              completed: session.completed,
              force: wasPlaying && !session.playing,
            ),
          );
          if (_appInBackground && session.playing) {
            unawaited(_checkpointPlayback(pause: true));
          }
        }
      },
      onFailure: (reason) {
        if (isCurrent()) _tryNextSource(reason);
      },
    );
    _embedSession = session;

    try {
      var bridge = await rootBundle.loadString(
        AppEnvironment.assetPath('assets/player/embed_bridge.js'),
      );
      final resumeHelper = await rootBundle.loadString(
        AppEnvironment.assetPath('assets/player/playback_resume.js'),
      );
      final startupHelper = await rootBundle.loadString(
        AppEnvironment.assetPath('assets/player/embed_startup.js'),
      );
      final resumeConfiguration = buildEmbedPlaybackConfiguration(
        playerUrl: source.url,
        resumePlayback: _resumePlayback,
        resumePositionMs: _resumePositionMs,
        durationMs: _resumeDurationMs,
        isTv: widget.isTv,
      );
      final helpers = '$resumeConfiguration$resumeHelper\n$startupHelper';
      bridge = '$helpers\n$bridge';
      if (!isCurrent()) return;
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.setBackgroundColor(Colors.black);
      if (controller.platform is AndroidWebViewController) {
        await (controller.platform as AndroidWebViewController)
            .setMediaPlaybackRequiresUserGesture(false);
      }
      await controller.addJavaScriptChannel(
        'PlayerBridge',
        onMessageReceived: (message) {
          if (!isCurrent()) return;
          if (!widget.isTv) {
            final castCandidate = CastMediaCandidate.tryParse(message.message);
            if (castCandidate != null) {
              _observedCastMedia = castCandidate;
              if (!_castMediaReady.value) _castMediaReady.value = true;
              return;
            }
          }
          if (session.receive(message.message) &&
              session.progressRequestId == _progressRequestId &&
              _progressRequestId != null &&
              !session.restoring) {
            final sample = _progressSample;
            if (sample != null && !sample.isCompleted) sample.complete();
          }
        },
      );
      if (controller.platform is AndroidWebViewController) {
        final webViewId =
            (controller.platform as AndroidWebViewController).webViewIdentifier;
        unawaited(
          controller
              .getUserAgent()
              .then((agent) {
                if (isCurrent() && agent != null && agent.isNotEmpty) {
                  _castUserAgent = agent;
                }
              })
              .catchError((_) {}),
        );
        try {
          final script = await rootBundle.loadString(
            AppEnvironment.assetPath('assets/player/embed_media_observer.js'),
          );
          final castObserver = widget.isTv
              ? ''
              : await rootBundle.loadString(
                  AppEnvironment.assetPath(
                    'assets/player/embed_cast_observer.js',
                  ),
                );
          if (!isCurrent()) return;
          final installed = await AppFrameObserver.install(
            webViewId,
            widget.isTv
                ? '$helpers\n$script'
                : '$helpers\n$script\n$castObserver',
          );
          if (!isCurrent()) {
            await AppFrameObserver.remove(webViewId);
            return;
          }
          if (installed) {
            _observedWebViewId = webViewId;
            bridge = 'window.__cineyNativeFrameObserver = true;\n$bridge';
          } else {
            AppLogger.warn(
              'WebView sem observação de frames; próximo episódio manual disponível.',
              tag: 'PLAYER',
            );
          }
          if (!widget.isTv) {
            final castObserver = AppPlatformServices.current.directCasting;
            if (castObserver != null) {
              unawaited(
                castObserver
                    .attachFrameObserver(webViewId)
                    .catchError((_) => false),
              );
            }
          }
        } catch (error) {
          AppLogger.warn(
            'Observador de episódios indisponível: $error',
            tag: 'PLAYER',
          );
        }
      }
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            if (!isCurrent()) return;
            if (!allowsEmbedNavigation(source.url, url)) {
              session.fail('O servidor redirecionou para uma página externa.');
              return;
            }
            session.pageStarted();
            AppLogger.debug(
              'Estrutura do iframe iniciada para ${source.server}.',
              tag: 'WEBVIEW',
            );
          },
          onPageFinished: (url) {
            if (!isCurrent()) return;
            if (widget.isTv && url == embedDocumentBaseUrl) {
              unawaited(
                controller
                    .runJavaScript('''
                (() => {
                  const frame = document.querySelector('iframe');
                  if (!frame) return;
                  frame.focus();
                  try { frame.contentWindow.focus(); } catch (_) {}
                })();
              ''')
                    .catchError((Object error) {
                      AppLogger.debug(
                        'Não foi possível direcionar o foco ao player embed.',
                        tag: 'WEBVIEW',
                      );
                    }),
              );
            }
            AppLogger.debug(
              'Documento do iframe carregado para ${source.server}; reprodução sob controle do fornecedor.',
              tag: 'WEBVIEW',
            );
          },
          onWebResourceError: (error) {
            if (!isCurrent()) return;
            AppLogger.warn(
              'Falha WebView em ${source.server}: ${error.errorCode} - ${error.description} (página principal: ${error.isForMainFrame}).',
              tag: 'WEBVIEW',
            );
            if (error.isForMainFrame == true || error.url == source.url) {
              session.fail('Servidor indisponível (${error.errorCode}).');
            }
          },
          onHttpError: (error) {
            if (!isCurrent() ||
                (error.request?.uri != mainPage &&
                    error.request?.uri != Uri.parse(source.url))) {
              return;
            }
            session.fail(
              'Servidor retornou erro HTTP ${error.response?.statusCode}.',
            );
          },
          onNavigationRequest: (request) {
            if (!isCurrent()) return NavigationDecision.prevent;
            if (allowsEmbedNavigation(
              source.url,
              request.url,
              mainFrame: request.isMainFrame,
            )) {
              return NavigationDecision.navigate;
            }
            AppLogger.warn(
              'Redirecionamento externo bloqueado: ${Uri.tryParse(request.url)?.host}.',
              tag: 'WEBVIEW',
            );
            return NavigationDecision.prevent;
          },
        ),
      );
      if (!isCurrent()) return;
      AppLogger.info(
        'Incorporando ${source.server} via iframe: ${source.url}',
        tag: 'WEBVIEW',
      );
      await controller.loadHtmlString(
        buildEmbedDocument(source.url, bridge),
        baseUrl: embedDocumentBaseUrl,
      );
    } catch (error, stack) {
      if (!isCurrent()) return;
      AppLogger.error(
        'Falha ao configurar ${source.server}: $error',
        tag: 'WEBVIEW',
        stackTrace: stack,
      );
      session.fail('Não foi possível abrir o servidor.');
    }
  }

  // ══════════════════════════════════════════════
  // Controles exclusivos das fontes diretas no player nativo.
  // ══════════════════════════════════════════════
  void _executePlayPause() {
    if (_videoPlayerController != null) {
      if (_videoPlayerController!.value.isPlaying) {
        _videoPlayerController!.pause();
        unawaited(_checkpointPlayback(pause: true));
        setState(() => _isPlaying = false);
      } else {
        _videoPlayerController!.play();
        setState(() => _isPlaying = true);
      }
    }
    _startHideControlsTimer();
  }

  void _executeSeekRelative(int seconds) {
    if (_videoPlayerController != null) {
      final newPos =
          _videoPlayerController!.value.position + Duration(seconds: seconds);
      _videoPlayerController!.seekTo(newPos);
    }
    _startHideControlsTimer();
  }

  KeyEventResult _handleRemoteMediaKey(KeyEvent event) {
    if (!widget.isTv ||
        event is! KeyDownEvent ||
        _videoPlayerController == null) {
      return KeyEventResult.ignored;
    }

    // Visible controls own D-pad navigation and OK activation.
    if (_controlsVisible &&
        {
          LogicalKeyboardKey.select,
          LogicalKeyboardKey.enter,
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
        }.contains(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.mediaPlayPause:
      case LogicalKeyboardKey.select:
      case LogicalKeyboardKey.enter:
        if (!_controlsVisible) {
          setState(() => _controlsVisible = true);
          _startHideControlsTimer();
        } else {
          _executePlayPause();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaRewind:
      case LogicalKeyboardKey.arrowLeft:
        if (!_controlsVisible) {
          setState(() => _controlsVisible = true);
        }
        _executeSeekRelative(-10);
        setState(() => _showDoubleTapRewind = true);
        Future.delayed(const Duration(milliseconds: 600), () {
          if (mounted) setState(() => _showDoubleTapRewind = false);
        });
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaFastForward:
      case LogicalKeyboardKey.arrowRight:
        if (!_controlsVisible) {
          setState(() => _controlsVisible = true);
        }
        _executeSeekRelative(10);
        setState(() => _showDoubleTapForward = true);
        Future.delayed(const Duration(milliseconds: 600), () {
          if (mounted) setState(() => _showDoubleTapForward = false);
        });
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
      case LogicalKeyboardKey.arrowDown:
        setState(() => _controlsVisible = !_controlsVisible);
        if (_controlsVisible) _startHideControlsTimer();
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  void _executeSeekTo(Duration target) {
    if (_videoPlayerController != null) {
      _videoPlayerController!.seekTo(target);
    }
    _startHideControlsTimer();
  }

  KeyEventResult _handleTvPointerKey(KeyEvent event, Size size) {
    if (!widget.isTv ||
        !_tvPointerEnabled ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }

    final position =
        _tvPointerPosition ?? Offset(size.width / 2, size.height / 2);
    const step = 36.0;
    final nextPosition = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => Offset(position.dx, position.dy - step),
      LogicalKeyboardKey.arrowDown => Offset(position.dx, position.dy + step),
      LogicalKeyboardKey.arrowLeft => Offset(position.dx - step, position.dy),
      LogicalKeyboardKey.arrowRight => Offset(position.dx + step, position.dy),
      _ => null,
    };

    if (nextPosition != null) {
      setState(() {
        _tvPointerPosition = Offset(
          nextPosition.dx.clamp(12.0, size.width - 12.0),
          nextPosition.dy.clamp(12.0, size.height - 12.0),
        );
      });
      return KeyEventResult.handled;
    }

    final isSelectKey =
        event.logicalKey == LogicalKeyboardKey.select ||
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter ||
        event.logicalKey == LogicalKeyboardKey.gameButtonA;
    if (isSelectKey) {
      if (event is KeyDownEvent) {
        unawaited(_dispatchTvPointerTap(position, size));
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  Future<void> _dispatchTvPointerTap(Offset position, Size size) async {
    if (size.width <= 0 || size.height <= 0) return;
    final button = _nextEpisodeButtonKey.currentContext?.findRenderObject();
    if (button is RenderBox && button.hasSize) {
      final bounds = button.localToGlobal(Offset.zero) & button.size;
      if (bounds.contains(position)) {
        if (!_nextEpisodeLoading) unawaited(_advanceEpisode());
        return;
      }
    }
    try {
      await _tvPointerChannel.invokeMethod<bool>('tap', {
        'x': position.dx / size.width,
        'y': position.dy / size.height,
      });
    } on PlatformException catch (error) {
      AppLogger.warn(
        'Não foi possível clicar no player da TV: ${error.code}.',
        tag: 'WEBVIEW',
      );
    } on MissingPluginException {
      AppLogger.warn(
        'O controle virtual está disponível apenas na versão TV.',
        tag: 'WEBVIEW',
      );
    }
  }

  void _tryNextSource(String reason) {
    if (!mounted) return;
    AppLogger.warn(
      'Falha no servidor ${_currentSourceIndex + 1}: $reason',
      tag: 'PLAYER',
    );
    final next = List.generate(
      _sources.length,
      (offset) => (_currentSourceIndex + 1 + offset) % _sources.length,
    ).where((index) => !_attemptedSources.contains(index)).firstOrNull;
    if (next != null) {
      final nextSource = _sources[next];
      AppLogger.info(
        'Alternando automaticamente para ${nextSource.server}.',
        tag: 'PLAYER',
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(
                Icons.swap_horiz_rounded,
                color: Colors.white,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '$reason Fallback automático → ${nextSource.server} (${next + 1}/${_sources.length})',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
          backgroundColor: AppColors.primary,
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          margin: const EdgeInsets.all(16),
        ),
      );
      _initPlayerWithIndex(next, newAttempt: false);
    } else {
      AppLogger.error(
        'Todos os ${_sources.length} servidores falharam. $reason',
        tag: 'PLAYER',
      );
      setState(() {
        _isLoading = false;
        _errorMessage =
            '$reason Todos os ${_sources.length} servidores foram testados sem sucesso.';
      });
    }
  }

  Future<bool> _initNativePlayer(
    StreamSource source,
    int index, {
    bool fromTvEmbed = false,
    bool Function()? isRequestCurrent,
  }) async {
    VideoPlayerController? pendingController;
    try {
      final headers = {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36',
        'Accept': '*/*',
        if (!widget.isTv) ...{
          'Accept-Encoding': 'gzip, deflate',
          'Connection': 'keep-alive',
        },
        ...?source.headers,
      };

      final controller = VideoPlayerController.networkUrl(
        Uri.parse(source.url),
        httpHeaders: headers,
        formatHint: widget.isTv ? TvSourcePolicy.nativeFormat(source) : null,
      );
      pendingController = controller;

      _videoPlayerController = controller;

      await controller.initialize().timeout(
        Duration(seconds: widget.isTv ? 25 : 12),
        onTimeout: () {
          throw Exception('Tempo limite ao conectar com o servidor.');
        },
      );

      if (!mounted ||
          _videoPlayerController != controller ||
          isRequestCurrent?.call() == false) {
        if (_videoPlayerController == controller) _videoPlayerController = null;
        await controller.dispose();
        return false;
      }
      if (fromTvEmbed &&
          controller.value.duration > Duration.zero &&
          controller.value.duration < const Duration(minutes: 3)) {
        throw StateError('A mídia detectada é um clipe curto.');
      }
      if (widget.isTv && controller.isAudioTrackSupportAvailable()) {
        try {
          final tracks = await controller.getAudioTracks();
          final portuguese = tracks.where(
            (track) => const [
              'pt',
              'por',
              'pt-br',
              'pt-pt',
            ].contains(track.language?.toLowerCase().replaceAll('_', '-')),
          );
          if (source.audioType != AudioType.subtitled &&
              portuguese.isNotEmpty) {
            await controller.selectAudioTrack(portuguese.first.id);
          }
        } on PlatformException {
          AppLogger.warn(
            'O dispositivo não permitiu selecionar a faixa de áudio.',
            tag: 'TV_ENGINE',
          );
        }
      }
      final resumePosition = Duration(milliseconds: _resumePositionMs);
      if (_resumePlayback &&
          resumePosition > Duration.zero &&
          resumePosition < controller.value.duration) {
        await controller.seekTo(resumePosition);
      }
      if (!mounted ||
          _videoPlayerController != controller ||
          isRequestCurrent?.call() == false) {
        if (_videoPlayerController == controller) _videoPlayerController = null;
        await controller.dispose();
        return false;
      }
      _resumePending = false;
      _resumeDurationMs = controller.value.duration.inMilliseconds;
      AppLogger.success(
        'Player nativo pronto: ${source.server}.',
        tag: 'PLAYER',
      );
      String? lastPlaybackError;

      controller.addListener(() {
        if (!mounted || _videoPlayerController != controller) return;
        if (controller.value.hasError &&
            controller.value.errorDescription != lastPlaybackError) {
          lastPlaybackError = controller.value.errorDescription;
          if (widget.isTv) {
            setState(() {
              _isLoading = false;
              _errorMessage =
                  'Falha na reprodução. Recarregue ou escolha outro servidor.';
            });
          }
          AppLogger.error(
            'Erro durante reprodução em ${source.server}.',
            tag: 'PLAYER',
          );
        }
        if (_nativeProgressTimer?.isActive ?? false) return;
        _nativeProgressTimer = Timer(const Duration(milliseconds: 250), () {
          if (!mounted || _videoPlayerController != controller) return;
          final value = controller.value;
          final wasPlaying = _isPlaying;
          void updateProgress() {
            _currentPosition = value.position;
            _totalDuration = value.duration;
            _isPlaying = value.isPlaying;
          }

          if (!widget.isTv ||
              _controlsVisible ||
              wasPlaying != value.isPlaying ||
              value.isCompleted) {
            setState(updateProgress);
          } else {
            // Hidden TV controls need fresh values, not a screen rebuild.
            updateProgress();
          }
          unawaited(
            _saveWatchProgress(
              position: value.position,
              duration: value.duration,
              completed: value.isCompleted,
              force: value.isCompleted || (wasPlaying && !value.isPlaying),
            ),
          );
          if (value.isCompleted && !value.hasError) {
            unawaited(_onPlaybackEnded());
          }
        });
      });

      final chewie = ChewieController(
        videoPlayerController: controller,
        autoPlay: !_appInBackground && !_closingPlayer,
        looping: false,
        showControls: false, // Usamos nossa própria UI rica
        aspectRatio: controller.value.aspectRatio > 0
            ? controller.value.aspectRatio
            : 16 / 9,
        allowFullScreen: true,
      );

      if (mounted) {
        setState(() {
          _chewieController = chewie;
          _isLoading = false;
          if (fromTvEmbed) _tvEmbedSource = null;
        });
        if (widget.isTv) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _videoPlayerController == controller) {
              _playerFocusNode.requestFocus();
            }
          });
        }
      }
      return true;
    } catch (e, stack) {
      if (!mounted || _videoPlayerController != pendingController) return false;
      final controller = pendingController;
      if (controller != null) {
        try {
          await controller.dispose().timeout(const Duration(seconds: 2));
        } catch (disposeError) {
          AppLogger.warn(
            'Encerramento do player falhou (${disposeError.runtimeType}).',
            tag: 'PLAYER',
          );
        }
      }
      if (_videoPlayerController != controller) return false;
      _videoPlayerController = null;
      AppLogger.error(
        'Falha ao iniciar ${source.server} (${e.runtimeType}).',
        tag: 'PLAYER',
        stackTrace: stack,
      );
      if (!mounted || _currentSourceIndex != index || fromTvEmbed) return false;
      _tryNextSource('Não foi possível iniciar o vídeo.');
      return false;
    }
  }

  void _disposeCurrentPlayer({bool saveProgress = true}) {
    final nativeController = _videoPlayerController;
    if (saveProgress && nativeController?.value.isInitialized == true) {
      unawaited(
        _saveWatchProgress(
          position: nativeController!.value.position,
          duration: nativeController.value.duration,
          completed: nativeController.value.isCompleted,
          force: true,
        ),
      );
    } else if (saveProgress && _embedSession != null) {
      unawaited(
        _saveWatchProgress(
          position: Duration(
            milliseconds: (_embedSession!.position * 1000).round(),
          ),
          duration: Duration(
            milliseconds: (_embedSession!.duration * 1000).round(),
          ),
          completed: _embedSession!.completed,
          force: true,
        ),
      );
    }
    _nativeProgressTimer?.cancel();
    final sample = _progressSample;
    if (sample != null && !sample.isCompleted) sample.complete();
    final observedId = _observedWebViewId;
    _observedWebViewId = null;
    if (observedId != null) {
      unawaited(
        AppFrameObserver.remove(observedId).catchError((Object error) {
          AppLogger.warn('Falha ao remover observador: $error', tag: 'PLAYER');
        }),
      );
      if (!widget.isTv) {
        unawaited(
          AppPlatformServices.current.directCasting
                  ?.detachFrameObserver(observedId)
                  .catchError((_) {}) ??
              Future<void>.value(),
        );
      }
    }
    _nativeProgressTimer = null;
    _embedSession?.dispose();
    _embedSession = null;
    _chewieController?.dispose();
    _chewieController = null;
    _videoPlayerController?.dispose();
    _videoPlayerController = null;
    _webViewController = null;
    _tvEmbedSource = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppLogger.info('Player fechado: $_title.', tag: 'PLAYER');
    _nextEpisodeFocusNode.dispose();
    _hideControlsTimer?.cancel();
    _castDevicesSub?.cancel();
    _castStateSub?.cancel();
    if (_castDiscoveryStarted) {
      unawaited(
        AppPlatformServices.current.directCasting
                ?.stopDiscovery()
                .catchError((_) {}) ??
            Future<void>.value(),
      );
    }
    _castMediaReady.dispose();
    _castDevices.dispose();
    _castState.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(
      widget.isTv ? const [] : [DeviceOrientation.portraitUp],
    );
    _playerFocusNode.dispose();
    _tvPointerFocusNode.dispose();
    _tvEmbedSource = null;
    _disposeCurrentPlayer(saveProgress: !_allowExit);
    super.dispose();
  }

  String _formatDuration(Duration duration) {
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    return hours > 0
        ? '${twoDigits(hours)}:${twoDigits(minutes)}:${twoDigits(seconds)}'
        : '${twoDigits(minutes)}:${twoDigits(seconds)}';
  }

  @override
  Widget build(BuildContext context) {
    final tvSource = _tvEmbedSource;
    if (widget.isTv && tvSource != null) {
      return TvEmbedPlayer(
        key: ValueKey(_tvEmbedGeneration),
        source: tvSource,
        title: _title,
        allowExit: _allowExit,
        onExit: () => unawaited(_exitPlayer()),
        onSources: _showServerSelectorModal,
        onMedia: (media, isCurrent) async {
          if (!mounted ||
              _appInBackground ||
              _closingPlayer ||
              _tvEmbedSource != tvSource) {
            return false;
          }
          final dedicated = AppPlatformServices.current.tvPlayback;
          if (dedicated != null) {
            final browserSession = media.headers?['Referer'] != null;
            _dedicatedTvActive = true;
            var ready = false;
            try {
              final result = await dedicated(
                {
                  'url': media.url,
                  'pageUrl': media.headers?['Referer'],
                  'browserSession': browserSession,
                  'headers': media.headers ?? <String, String>{},
                  'title': _title,
                  'positionMs': _resumePlayback ? _resumePositionMs : 0,
                  'portuguese': media.audioType != AudioType.subtitled,
                },
                () {
                  ready = true;
                  // Browser transport still needs this widget's WebView for
                  // every HLS segment and seek. Dispose it only on return.
                  if (mounted && !browserSession) {
                    setState(() {
                      _tvEmbedSource = null;
                      _isLoading = true;
                    });
                  }
                },
              );
              if (!mounted) return true;
              final position = (result?['positionMs'] as num?)?.toInt() ?? 0;
              final duration = (result?['durationMs'] as num?)?.toInt() ?? 0;
              if (position > 0) _resumePositionMs = position;
              if (duration > 0) {
                await _saveWatchProgress(
                  position: Duration(milliseconds: position),
                  duration: Duration(milliseconds: duration),
                  completed: result?['completed'] == true,
                  force: true,
                );
              }
              if (!mounted) return true;
              if (result == null || result['error'] == true) {
                if (ready) {
                  setState(() {
                    _tvEmbedSource = tvSource;
                    _tvEmbedGeneration++;
                    _isLoading = false;
                  });
                }
                return false;
              }
              if (result['sources'] == true) {
                setState(() {
                  // Do not start the old provider behind the source dialog.
                  _tvEmbedSource = null;
                  _isLoading = false;
                  _controlsVisible = true;
                });
                await _showServerSelectorModal(restoreOnCancel: true);
              } else if (result['completed'] == true && _hasEpisode) {
                await _onPlaybackEnded();
              } else {
                await _exitPlayer();
              }
              return true;
            } on PlatformException {
              return false;
            } finally {
              _dedicatedTvActive = false;
            }
          }
          return _initNativePlayer(
            media,
            _currentSourceIndex,
            fromTvEmbed: true,
            isRequestCurrent: isCurrent,
          );
        },
        onNext: _nextEpisode != null && !_advancingEpisode
            ? () => unawaited(_advanceEpisode())
            : null,
      );
    }
    final subtitleText = _hasEpisode
        ? 'Temporada $_season • Episódio $_episode'
        : 'Filme Completo em HD';

    return PopScope(
      canPop: _allowExit,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          unawaited(_exitPlayer());
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _playerFocusNode,
          canRequestFocus: _videoPlayerController != null,
          skipTraversal: _videoPlayerController == null,
          onKeyEvent: (node, event) {
            if (!node.hasFocus) return KeyEventResult.ignored;
            return _handleRemoteMediaKey(event);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _webViewController == null ? _toggleControls : null,
            onDoubleTapDown: _webViewController != null
                ? null
                : (details) {
                    final screenWidth = MediaQuery.of(context).size.width;
                    if (details.localPosition.dx < screenWidth / 2) {
                      // Volta 10s
                      _executeSeekRelative(-10);
                      setState(() => _showDoubleTapRewind = true);
                      Future.delayed(const Duration(milliseconds: 600), () {
                        if (mounted) {
                          setState(() => _showDoubleTapRewind = false);
                        }
                      });
                    } else {
                      // Avança 10s
                      _executeSeekRelative(10);
                      setState(() => _showDoubleTapForward = true);
                      Future.delayed(const Duration(milliseconds: 600), () {
                        if (mounted) {
                          setState(() => _showDoubleTapForward = false);
                        }
                      });
                    }
                  },
            child: Stack(
              children: [
                // ── Área do Player de Vídeo ──
                Listener(
                  onPointerUp: _showEmbedControls,
                  child: Center(child: _buildPlayerContent()),
                ),

                // ── Feedback Visual de Duplo Toque (+10s / -10s) ──
                if (_showDoubleTapRewind)
                  Positioned(
                    left: 60,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          shape: BoxShape.circle,
                        ),
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.replay_10_rounded,
                              color: Colors.white,
                              size: 36,
                            ),
                            Text(
                              '-10s',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                if (_showDoubleTapForward)
                  Positioned(
                    right: 60,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          shape: BoxShape.circle,
                        ),
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.forward_10_rounded,
                              color: Colors.white,
                              size: 36,
                            ),
                            Text(
                              '+10s',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                // ── Overlay de Controles (Fade In/Out) ──
                if (!_isScreenLocked &&
                    _webViewController == null &&
                    !(widget.isTv && _isLoading))
                  AnimatedOpacity(
                    opacity: _controlsVisible ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 250),
                    child: IgnorePointer(
                      ignoring: !_controlsVisible,
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: widget.isTv
                              ? LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    Colors.black.withValues(alpha: 0.4),
                                    Colors.transparent,
                                    Colors.transparent,
                                    Colors.black.withValues(alpha: 0.85),
                                  ],
                                  stops: const [0.0, 0.20, 0.65, 1.0],
                                )
                              : LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    Colors.black.withValues(alpha: 0.85),
                                    Colors.transparent,
                                    Colors.transparent,
                                    Colors.black.withValues(alpha: 0.90),
                                  ],
                                  stops: const [0.0, 0.25, 0.70, 1.0],
                                ),
                        ),
                        child: SafeArea(
                          child: widget.isTv
                              ? Column(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 28,
                                        vertical: 16,
                                      ),
                                      child: Text(
                                        _title,
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 16,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                    _buildTvBottomBar(),
                                  ],
                                )
                              : Column(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    // ── Barra Superior (Top Bar) ──
                                    _buildTopBar(subtitleText),

                                    // ── Centro (Botão Play/Pause Grande e Navegação 10s) ──
                                    _buildCenterControls(),

                                    // ── Barra Inferior com Barra de Progresso e Ajustes ──
                                    _buildBottomBar(),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),

                if (!widget.isTv &&
                    _webViewController != null &&
                    !_isScreenLocked)
                  Positioned(
                    top: 12,
                    left: 12,
                    right: 12,
                    child: SafeArea(
                      child: AnimatedOpacity(
                        opacity: _controlsVisible ? 1 : 0,
                        duration: const Duration(milliseconds: 250),
                        child: IgnorePointer(
                          ignoring: !_controlsVisible,
                          child: ExcludeFocus(
                            excluding: !_controlsVisible,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                TextButton.icon(
                                  onPressed: () => unawaited(_exitPlayer()),
                                  style: TextButton.styleFrom(
                                    foregroundColor: Colors.white,
                                    backgroundColor: Colors.black.withValues(
                                      alpha: 0.72,
                                    ),
                                    side: const BorderSide(
                                      color: Colors.white24,
                                    ),
                                  ),
                                  icon: const Icon(Icons.arrow_back_rounded),
                                  label: const Text('Voltar'),
                                ),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _buildCastButton(
                                      showReadyColor: true,
                                      overlayStyle: true,
                                    ),
                                    if (_sources.length > 1)
                                      Container(
                                        decoration: BoxDecoration(
                                          color: Colors.black.withValues(
                                            alpha: 0.72,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          border: Border.all(
                                            color: Colors.white24,
                                          ),
                                        ),
                                        child: IconButton(
                                          icon: const Icon(
                                            Icons.dns_rounded,
                                            color: AppColors.primary,
                                          ),
                                          tooltip: 'Trocar Servidor',
                                          onPressed: _showServerSelectorModal,
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                // ── Botão de Desbloqueio da Tela ──
                if (_isScreenLocked && _webViewController == null)
                  Positioned(
                    left: 20,
                    top: 20,
                    child: SafeArea(
                      child: Container(
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(30),
                          border: Border.all(color: Colors.white24),
                        ),
                        child: IconButton(
                          icon: const Icon(
                            Icons.lock_rounded,
                            color: AppColors.primary,
                            size: 26,
                          ),
                          tooltip: 'Desbloquear Tela',
                          onPressed: () {
                            setState(() {
                              _isScreenLocked = false;
                              _controlsVisible = true;
                            });
                            _startHideControlsTimer();
                          },
                        ),
                      ),
                    ),
                  ),

                if (_hasEpisode &&
                    _isNearEpisodeEnd &&
                    !_isScreenLocked &&
                    (_nextEpisode != null ||
                        _nextEpisodeLoading ||
                        _nextEpisodeFailed ||
                        _advancingEpisode))
                  Positioned(
                    right: 16,
                    bottom: _webViewController != null ? 76 : 116,
                    child: SafeArea(child: _buildNextEpisodeButton()),
                  ),

                if (widget.isTv &&
                    _webViewController != null &&
                    _tvPointerEnabled)
                  Positioned.fill(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final size = Size(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        final position =
                            _tvPointerPosition ??
                            Offset(size.width / 2, size.height / 2);
                        return Focus(
                          focusNode: _tvPointerFocusNode,
                          autofocus: true,
                          onKeyEvent: (_, event) =>
                              _handleTvPointerKey(event, size),
                          child: IgnorePointer(
                            child: Stack(
                              children: [
                                Positioned(
                                  left: position.dx - 14,
                                  top: position.dy - 14,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: Colors.black87,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: AppColors.primary,
                                        width: 2,
                                      ),
                                    ),
                                    child: const SizedBox(
                                      width: 28,
                                      height: 28,
                                      child: Icon(
                                        Icons.near_me_rounded,
                                        color: Colors.white,
                                        size: 18,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ══════════════════════════════════════════════
  // Barra Superior com Título e Botões de Ação
  // ══════════════════════════════════════════════
  Widget _buildTopBar(String subtitleText) {
    final currentServer =
        _sources.isNotEmpty && _currentSourceIndex < _sources.length
        ? _sources[_currentSourceIndex].server
        : 'Servidor';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          // Botão Voltar
          Container(
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: IconButton(
              icon: const Icon(
                Icons.arrow_back_ios_new_rounded,
                color: Colors.white,
                size: 18,
              ),
              onPressed: () => unawaited(_exitPlayer()),
            ),
          ),
          const SizedBox(width: 14),

          // Título e Episódio
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _title,
                  style: AppTypography.headlineMedium.copyWith(
                    fontSize: 16,
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.25),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: AppColors.primary.withValues(alpha: 0.4),
                          width: 0.8,
                        ),
                      ),
                      child: Text(
                        currentServer,
                        style: const TextStyle(
                          color: AppColors.primary,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      subtitleText,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Botão Bloquear Tela
          IconButton(
            icon: const Icon(Icons.lock_open_rounded, color: Colors.white70),
            tooltip: 'Bloquear Toques na Tela',
            onPressed: () {
              setState(() {
                _isScreenLocked = true;
                _controlsVisible = false;
              });
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'Tela bloqueada. Toque no cadeado para liberar.',
                  ),
                  duration: Duration(seconds: 2),
                  backgroundColor: AppColors.surface,
                ),
              );
            },
          ),

          // Botão Trocar Servidor
          if (_sources.length > 1)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: IconButton(
                icon: const Icon(
                  Icons.dns_rounded,
                  color: AppColors.primary,
                  size: 20,
                ),
                tooltip: 'Trocar Servidor',
                onPressed: () {
                  _startHideControlsTimer();
                  _showServerSelectorModal();
                },
              ),
            ),

          // Botão Transmitir para TV (CastLite headless no Mobile)
          if (!widget.isTv)
            _buildCastButton(showReadyColor: true, overlayStyle: false),

          // Botão Menu de Configurações do Player
          Container(
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
            ),
            child: IconButton(
              icon: const Icon(
                Icons.tune_rounded,
                color: Colors.white,
                size: 20,
              ),
              tooltip: 'Configurações do Player',
              onPressed: () {
                _startHideControlsTimer();
                _showSettingsModal();
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCastButton({
    required bool showReadyColor,
    required bool overlayStyle,
  }) {
    return ValueListenableBuilder<Map<String, dynamic>>(
      valueListenable: _castState,
      builder: (context, state, _) {
        final status = (state['state'] as String? ?? 'idle').toLowerCase();
        final active = status != 'idle' && status != 'unavailable';
        return ValueListenableBuilder<bool>(
          valueListenable: _castMediaReady,
          builder: (context, ready, _) {
            final iconColor = active
                ? AppColors.primary
                : (showReadyColor && ready ? Colors.greenAccent : Colors.white);
            return Container(
              margin: overlayStyle
                  ? const EdgeInsets.only(right: 8)
                  : const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(
                color: overlayStyle
                    ? Colors.black.withValues(alpha: 0.72)
                    : (active
                          ? AppColors.primary.withValues(alpha: 0.2)
                          : Colors.white.withValues(alpha: 0.1)),
                borderRadius: BorderRadius.circular(overlayStyle ? 12 : 10),
                border: overlayStyle
                    ? Border.all(
                        color: active ? AppColors.primary : Colors.white24,
                      )
                    : null,
              ),
              child: IconButton(
                icon: Icon(
                  active ? Icons.cast_connected_rounded : Icons.cast_rounded,
                  color: iconColor,
                  size: overlayStyle ? null : 20,
                ),
                tooltip: 'Transmitir para TV',
                onPressed: () {
                  if (!overlayStyle) _startHideControlsTimer();
                  unawaited(_castToTv());
                },
              ),
            );
          },
        );
      },
    );
  }

  int _currentResumePositionMs() {
    if (_currentPosition.inMilliseconds > 0) {
      return _currentPosition.inMilliseconds;
    }
    return ((_embedSession?.position ?? 0) * 1000).round();
  }

  List<StreamSource> _sourcesWithResolvedCurrent(StreamSource resolved) {
    final copy = List<StreamSource>.of(_sources);
    if (_currentSourceIndex >= 0 && _currentSourceIndex < copy.length) {
      copy[_currentSourceIndex] = resolved;
    } else {
      copy.insert(0, resolved);
    }
    return copy;
  }

  StreamSource? _resolveDirectCastSource(StreamSource currentSource) {
    if (!currentSource.isEmbed && currentSource.isDirect) {
      return currentSource;
    }
    final observed = _observedCastMedia;
    if (observed != null) {
      return observed.toDirectSource(currentSource);
    }
    return null;
  }

  Future<StreamSource?> _waitForDirectCastSource(
    StreamSource currentSource,
  ) async {
    final immediate = _resolveDirectCastSource(currentSource);
    if (immediate != null) return immediate;
    final deadline = DateTime.now().add(const Duration(seconds: 4));
    while (mounted && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final found = _resolveDirectCastSource(currentSource);
      if (found != null) return found;
    }
    return null;
  }

  Future<bool> _sendToCineyTvAccount(StreamSource source) async {
    final client = ref.read(supabaseClientProvider);
    if (client == null) {
      _showCastMessage('player.cast.failed');
      return false;
    }
    await _checkpointPlayback(pause: true);
    if (!mounted) return false;
    final command = TvCastPlaybackCommand(
      contentId: widget.contentId,
      pluginId: widget.pluginId,
      title: _title,
      contentTitle: widget.contentTitle ?? _title,
      posterUrl: widget.posterUrl,
      mediaType: widget.mediaType,
      server: source.server,
      resumePositionMs: _currentResumePositionMs(),
      season: _season,
      episode: _episode,
    );
    try {
      await TvCastService(client).send(command);
      if (mounted) _showCastMessage('player.cast.sent');
      return true;
    } catch (error) {
      AppLogger.warn(
        'Falha ao enviar reprodução ao receiver (${error.runtimeType}).',
        tag: 'CAST',
      );
      if (mounted) _showCastMessage('player.cast.failed');
      return false;
    }
  }

  Future<void> _openAssistedCast(StreamSource source) async {
    await _checkpointPlayback(pause: true);
    if (!mounted) return;
    await CastLiteBridgeService.launchCast(
      context: context,
      source: source,
      sources: _sources,
      title: widget.contentTitle ?? _title,
      posterUrl: widget.posterUrl,
      resumePositionMs: _currentResumePositionMs(),
      contentId: widget.contentId,
      season: _season,
      episode: _episode,
    );
  }

  Future<String?> _castDirectToDevice(
    CastDeviceInfo device,
    StreamSource currentSource,
    BuildContext sheetContext,
  ) async {
    final directSource = await _waitForDirectCastSource(currentSource);
    if (!mounted) return null;
    if (directSource == null) {
      // Sem URL direta capturada ainda: fecha o painel, pausa e abre o modo assistido.
      if (sheetContext.mounted) Navigator.of(sheetContext).pop();
      await _openAssistedCast(currentSource);
      return null;
    }
    await _checkpointPlayback(pause: true);
    if (!mounted) return null;
    final errorMessage = await CastLiteBridgeService.castDirect(
      context: context,
      deviceId: device.id,
      source: directSource,
      sources: _sourcesWithResolvedCurrent(directSource),
      title: widget.contentTitle ?? _title,
      posterUrl: widget.posterUrl,
      resumePositionMs: _currentResumePositionMs(),
      contentId: widget.contentId,
      season: _season,
      episode: _episode,
      userAgent: _castUserAgent,
    );
    if (errorMessage == null && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Transmitindo para ${device.name}.')),
      );
    }
    return errorMessage;
  }

  Future<void> _castToTv() async {
    if (_sources.isEmpty ||
        _currentSourceIndex < 0 ||
        _currentSourceIndex >= _sources.length) {
      _showCastMessage('player.cast.failed');
      return;
    }

    final source = _sources[_currentSourceIndex];

    // No host TV, mantém o envio direto via conta Supabase.
    if (widget.isTv) {
      await _sendToCineyTvAccount(source);
      return;
    }

    final directCasting = AppPlatformServices.current.directCasting;
    if (directCasting == null) {
      await _openAssistedCast(source);
      return;
    }

    if (!_castDiscoveryStarted) {
      unawaited(_initDirectCasting());
    }
    final hasAccount = ref.read(supabaseClientProvider) != null;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) => CastControlSheet(
        title: widget.contentTitle ?? _title,
        devices: _castDevices,
        castState: _castState,
        mediaReady: _castMediaReady,
        hasCineyTvAccount: hasAccount,
        onRefresh: () async {
          final updated = await directCasting.startDiscovery();
          if (mounted) _castDevices.value = updated;
        },
        onSelectDevice: (device) =>
            _castDirectToDevice(device, source, sheetContext),
        onSendToCineyTv: () => _sendToCineyTvAccount(source),
        onOpenAssistedMode: () => _openAssistedCast(source),
        onCommand: (action, {positionMs}) =>
            directCasting.command(action, positionMs: positionMs),
        onChangeServer: _sources.length > 1 ? _showServerSelectorModal : null,
      ),
    );
  }

  void _showCastMessage(String key) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(context.tr(key)),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  // ══════════════════════════════════════════════
  // Controles Centrais (Play, Pause, -10s, +10s)
  // ══════════════════════════════════════════════
  Widget _buildCenterControls() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(
          iconSize: 42,
          icon: const Icon(Icons.replay_10_rounded, color: Colors.white),
          onPressed: () => _executeSeekRelative(-10),
        ),
        const SizedBox(width: 28),
        Container(
          decoration: BoxDecoration(
            color: AppColors.primary,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: AppColors.primary.withValues(alpha: 0.4),
                blurRadius: 16,
                spreadRadius: 2,
              ),
            ],
          ),
          child: IconButton(
            iconSize: 48,
            icon: Icon(
              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              color: Colors.white,
            ),
            onPressed: _executePlayPause,
          ),
        ),
        const SizedBox(width: 28),
        IconButton(
          iconSize: 42,
          icon: const Icon(Icons.forward_10_rounded, color: Colors.white),
          onPressed: () => _executeSeekRelative(10),
        ),
      ],
    );
  }

  // ══════════════════════════════════════════════
  // Barra Inferior com Slider e Ações Rápidas
  // ══════════════════════════════════════════════
  Widget _buildBottomBar() {
    final maxSeconds = _totalDuration.inSeconds > 0
        ? _totalDuration.inSeconds.toDouble()
        : 1.0;
    final currentSeconds = _isDraggingSlider
        ? _dragSliderValue
        : _currentPosition.inSeconds.toDouble().clamp(0.0, maxSeconds);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Slider de Progresso
          if (_totalDuration.inSeconds > 0)
            Row(
              children: [
                Text(
                  _formatDuration(_currentPosition),
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      thumbColor: AppColors.primary,
                      activeTrackColor: AppColors.primary,
                      inactiveTrackColor: Colors.white24,
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                    ),
                    child: Slider(
                      value: currentSeconds,
                      min: 0.0,
                      max: maxSeconds,
                      onChangeStart: (_) {
                        setState(() => _isDraggingSlider = true);
                      },
                      onChanged: (val) {
                        setState(() => _dragSliderValue = val);
                      },
                      onChangeEnd: (val) {
                        setState(() => _isDraggingSlider = false);
                        _executeSeekTo(Duration(seconds: val.toInt()));
                      },
                    ),
                  ),
                ),
                Text(
                  _formatDuration(_totalDuration),
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ],
            ),

          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // Informação de Qualidade e Áudio Atual
              Row(
                children: [
                  _buildPillBadge(
                    icon: Icons.high_quality_rounded,
                    label: 'Qualidade',
                    onTap: _showQualityModal,
                  ),
                  const SizedBox(width: 8),
                  _buildPillBadge(label: 'Áudio', onTap: _showAudioModal),
                  const SizedBox(width: 8),
                  _buildPillBadge(
                    icon: Icons.subtitles_rounded,
                    label: 'Legendas',
                    onTap: _showSubtitleModal,
                  ),
                ],
              ),

              // Ações do lado direito
              Row(
                children: [
                  if (!widget.isTv)
                    IconButton(
                      icon: const Icon(
                        Icons.cast_rounded,
                        color: Colors.white70,
                      ),
                      tooltip: context.tr('player.cast'),
                      onPressed: () => unawaited(_castToTv()),
                    ),
                  // Recarregar / Reiniciar Stream
                  IconButton(
                    icon: const Icon(
                      Icons.refresh_rounded,
                      color: Colors.white70,
                    ),
                    tooltip: context.tr('player.reload'),
                    onPressed: () => _initPlayerWithIndex(_currentSourceIndex),
                  ),
                  // Proporção de Tela
                  IconButton(
                    icon: const Icon(
                      Icons.aspect_ratio_rounded,
                      color: Colors.white70,
                    ),
                    tooltip: 'Formato da Tela',
                    onPressed: _showAspectRatioModal,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPillBadge({
    IconData? icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return FocusableSurface(
      onTap: () {
        _startHideControlsTimer();
        onTap();
      },
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: AppColors.primary),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTvLoadingScreen() {
    return Container(
      color: Colors.black,
      alignment: Alignment.center,
      child: const Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            'CiNey',
            style: TextStyle(
              color: Colors.white,
              fontSize: 34,
              fontWeight: FontWeight.w400,
              letterSpacing: 1.2,
            ),
          ),
          SizedBox(height: 28),
          SizedBox(
            width: 32,
            height: 32,
            child: CircularProgressIndicator(
              color: Colors.white,
              strokeWidth: 2.8,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTvBottomBar() {
    final maxSeconds = _totalDuration.inSeconds > 0
        ? _totalDuration.inSeconds.toDouble()
        : 1.0;
    final currentSeconds = _isDraggingSlider
        ? _dragSliderValue
        : _currentPosition.inSeconds.toDouble().clamp(0.0, maxSeconds);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            iconSize: 32,
            icon: Icon(
              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              color: Colors.white,
            ),
            onPressed: _executePlayPause,
          ),
          const SizedBox(width: 14),
          Text(
            _formatDuration(_currentPosition),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                thumbColor: const Color(0xFF29B6F6),
                activeTrackColor: const Color(0xFF29B6F6),
                inactiveTrackColor: Colors.white24,
                trackHeight: 3.5,
                thumbShape: const RoundSliderThumbShape(
                  enabledThumbRadius: 4.5,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 8),
              ),
              child: Slider(
                value: currentSeconds,
                min: 0.0,
                max: maxSeconds,
                onChangeStart: (_) {
                  setState(() => _isDraggingSlider = true);
                },
                onChanged: (val) {
                  setState(() => _dragSliderValue = val);
                },
                onChangeEnd: (val) {
                  setState(() => _isDraggingSlider = false);
                  _executeSeekTo(Duration(seconds: val.toInt()));
                },
              ),
            ),
          ),
          const SizedBox(width: 14),
          Text(
            _formatDuration(_totalDuration),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.5,
            ),
          ),
        ],
      ),
    );
  }

  // ══════════════════════════════════════════════
  // Conteúdo do Player (WebView / Chewie)
  // ══════════════════════════════════════════════
  Widget _buildPlayerContent() {
    if (_isLoading && _webViewController == null) {
      if (widget.isTv) {
        return _buildTvLoadingScreen();
      }

      final currentServer =
          _sources.isNotEmpty && _currentSourceIndex < _sources.length
          ? _sources[_currentSourceIndex].server
          : 'Buscando servidor';
      final serverPos = _sources.isNotEmpty
          ? 'Servidor ${_currentSourceIndex + 1}/${_sources.length}'
          : '';

      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircularProgressIndicator(color: AppColors.primary),
          const SizedBox(height: 16),
          Text(
            'Conectando ao $currentServer...',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 6),
          if (serverPos.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.primary.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: AppColors.primary.withValues(alpha: 0.3),
                ),
              ),
              child: Text(
                '$serverPos • Fallback automático ativado',
                style: const TextStyle(
                  color: AppColors.primary,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          const SizedBox(height: 6),
          const Text(
            'Carregando streams em alta qualidade (Dublado/Legendado)',
            style: TextStyle(color: Colors.white54, fontSize: 12),
          ),
        ],
      );
    }

    if (_errorMessage != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(
              Icons.error_outline_rounded,
              size: 54,
              color: Colors.redAccent,
            ),
            const SizedBox(height: 14),
            Text(
              _errorMessage!,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ElevatedButton.icon(
                  onPressed: () => _initPlayerWithIndex(0),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 12,
                    ),
                  ),
                  icon: const Icon(Icons.refresh_rounded, color: Colors.white),
                  label: const Text(
                    'Tentar Novamente',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (_sources.length > 1) ...[
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: _showServerSelectorModal,
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Colors.white30),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                    ),
                    icon: const Icon(Icons.dns_rounded, color: Colors.white),
                    label: const Text(
                      'Outros Servidores',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      );
    }

    // The provider owns playback controls for embedded sources.
    if (_webViewController != null) {
      final controller = _webViewController!;
      Widget webView;
      if (widget.isTv && controller.platform is AndroidWebViewController) {
        final params =
            AndroidWebViewWidgetCreationParams.fromPlatformWebViewWidgetCreationParams(
              PlatformWebViewWidgetCreationParams(
                controller: controller.platform,
              ),
              displayWithHybridComposition: true,
            );
        webView = WebViewWidget.fromPlatformCreationParams(params: params);
      } else {
        webView = WebViewWidget(controller: controller);
      }

      if (widget.isTv && _isLoading) {
        return Stack(
          fit: StackFit.expand,
          children: [webView, _buildTvLoadingScreen()],
        );
      }
      return webView;
    }
    // ── Player Nativo (Chewie) ──
    if (_chewieController != null &&
        _videoPlayerController != null &&
        _videoPlayerController!.value.isInitialized) {
      return AspectRatio(
        aspectRatio:
            _selectedAspectRatio.ratio ??
            (_videoPlayerController!.value.aspectRatio > 0
                ? _videoPlayerController!.value.aspectRatio
                : 16 / 9),
        child: Chewie(controller: _chewieController!),
      );
    }

    return const SizedBox.shrink();
  }

  // ══════════════════════════════════════════════
  // Modais de Configuração e Ajustes
  // ══════════════════════════════════════════════

  void _showSettingsModal() {
    _showAppModal(
      title: context.tr('player.settings'),
      subtitle: context.tr('player.settings_help'),
      children: [
        _buildSettingsItem(
          icon: Icons.hd_rounded,
          title: context.tr('player.quality.title'),
          subtitle: 'Qualidade disponível por servidor',
          onTap: () {
            Navigator.pop(context);
            _showQualityModal();
          },
        ),
        _buildSettingsItem(
          icon: Icons.audiotrack_rounded,
          title: context.tr('player.audio.title'),
          subtitle: 'Consultar faixas disponíveis',
          onTap: () {
            Navigator.pop(context);
            _showAudioModal();
          },
        ),
        _buildSettingsItem(
          icon: Icons.subtitles_rounded,
          title: context.tr('player.subtitle.title'),
          subtitle: 'Disponibilidade conforme o provedor',
          onTap: () {
            Navigator.pop(context);
            _showSubtitleModal();
          },
        ),
        _buildSettingsItem(
          icon: Icons.dns_rounded,
          title: context.tr('player.server.title'),
          subtitle: _sources.isNotEmpty
              ? '${_sources[_currentSourceIndex].server} • ${_sources[_currentSourceIndex].audioType.label}'
              : context.tr('player.server.default'),
          onTap: () {
            Navigator.pop(context);
            _showServerSelectorModal();
          },
        ),
        _buildSettingsItem(
          icon: Icons.aspect_ratio_rounded,
          title: context.tr('player.aspect.title'),
          subtitle: context.tr('player.aspect.${_selectedAspectRatio.name}'),
          onTap: () {
            Navigator.pop(context);
            _showAspectRatioModal();
          },
        ),
      ],
    );
  }

  void _showQualityModal() {
    _showAppModal(
      title: context.tr('player.quality.modal'),
      subtitle:
          'A qualidade depende da fonte. Selecione um servidor para trocar a transmissão.',
      children: [
        for (var i = 0; i < _sources.length; i++)
          _buildSelectableTile(
            title: '${_sources[i].server} • ${_sources[i].quality}',
            subtitle: 'Qualidade informada pelo servidor',
            isSelected: i == _currentSourceIndex,
            onTap: () {
              Navigator.pop(context);
              _initPlayerWithIndex(i);
            },
          ),
      ],
    );
  }

  Future<void> _showAudioModal() async {
    final controller = _videoPlayerController;
    if (controller == null || !controller.isAudioTrackSupportAvailable()) {
      _showCapabilityHelp(
        'Áudio',
        'Use os controles do provedor quando disponíveis. Esta fonte não expõe faixas de áudio ao aplicativo.',
      );
      return;
    }
    try {
      final tracks = await controller.getAudioTracks();
      if (!mounted || controller != _videoPlayerController) return;
      if (tracks.isEmpty) {
        _showCapabilityHelp(
          'Áudio',
          'Nenhuma faixa alternativa foi informada pelo player.',
        );
        return;
      }
      await _showAppModal(
        title: 'Áudio',
        subtitle: 'Faixas disponíveis nesta transmissão',
        children: tracks
            .map(
              (track) => _buildSelectableTile(
                title: track.label ?? track.language ?? track.id,
                subtitle: track.language ?? '',
                isSelected: track.isSelected,
                onTap: () async {
                  Navigator.pop(context);
                  try {
                    await controller.selectAudioTrack(track.id);
                    if (mounted && controller == _videoPlayerController) {
                      setState(() {});
                    }
                  } catch (_) {
                    if (mounted) {
                      _showCapabilityHelp(
                        'Áudio',
                        'Não foi possível mudar a faixa de áudio.',
                      );
                    }
                  }
                },
              ),
            )
            .toList(),
      );
    } catch (_) {
      if (mounted) {
        _showCapabilityHelp(
          'Áudio',
          'Não foi possível consultar as faixas de áudio.',
        );
      }
    }
  }

  void _showSubtitleModal() {
    _showCapabilityHelp(
      'Legendas',
      'Use o seletor de legendas do provedor quando disponível. Esta integração não permite selecionar legendas pelo aplicativo.',
    );
  }

  void _showCapabilityHelp(String title, String message) {
    _showAppModal(title: title, subtitle: message, children: const []);
  }

  void _showAspectRatioModal() {
    _showAppModal(
      title: context.tr('player.aspect.modal'),
      subtitle: context.tr('player.aspect.help'),
      children: AspectRatioMode.values.map((mode) {
        final isSelected = _selectedAspectRatio == mode;
        return _buildSelectableTile(
          icon: Icons.fit_screen_rounded,
          title: context.tr('player.aspect.${mode.name}'),
          subtitle: context.tr(
            mode == AspectRatioMode.standard
                ? 'player.aspect.standard_help'
                : 'player.aspect.fill_help',
          ),
          isSelected: isSelected,
          onTap: () {
            setState(() => _selectedAspectRatio = mode);
            Navigator.pop(context);
          },
        );
      }).toList(),
    );
  }

  Future<void> _showServerSelectorModal({bool restoreOnCancel = false}) async {
    var selected = false;
    // Determina a cor e ícone baseado no tipo de áudio do servidor
    Color badgeColorFor(AudioType type) {
      switch (type) {
        case AudioType.dubbed:
          return const Color(0xFF00C853); // Verde vibrante
        case AudioType.subtitled:
          return const Color(0xFFFF9100); // Laranja
        case AudioType.mixed:
          return const Color(0xFF448AFF); // Azul
      }
    }

    IconData iconFor(AudioType type, bool isSelected) {
      if (isSelected) return Icons.play_circle_fill_rounded;
      switch (type) {
        case AudioType.dubbed:
          return Icons.record_voice_over_rounded;
        case AudioType.subtitled:
          return Icons.subtitles_rounded;
        case AudioType.mixed:
          return Icons.language_rounded;
      }
    }

    String subtitleFor(StreamSource source) {
      switch (source.audioType) {
        case AudioType.dubbed:
          return context
              .tr('player.server.dubbed')
              .replaceAll('{quality}', source.quality);
        case AudioType.subtitled:
          return context
              .tr('player.server.subtitled')
              .replaceAll('{quality}', source.quality);
        case AudioType.mixed:
          return context
              .tr('player.server.mixed')
              .replaceAll('{quality}', source.quality);
      }
    }

    await _showAppModal(
      title: context.tr('player.server.modal'),
      subtitle: '🇧🇷 ${context.tr('player.server.help')}',
      children: _sources.asMap().entries.map((entry) {
        final index = entry.key;
        final source = entry.value;
        final isSelected = _currentSourceIndex == index;
        final badgeColor = badgeColorFor(source.audioType);

        return _buildSelectableTile(
          icon: iconFor(source.audioType, isSelected),
          title: source.server,
          subtitle: subtitleFor(source),
          isSelected: isSelected,
          badge: '${source.audioType.icon} ${source.audioType.label}',
          badgeColor: badgeColor,
          onTap: () {
            selected = true;
            Navigator.pop(context);
            _initPlayerWithIndex(index);
          },
        );
      }).toList(),
    );
    if (restoreOnCancel && !selected && mounted && !_closingPlayer) {
      await _initPlayerWithIndex(_currentSourceIndex);
    }
  }

  // ══════════════════════════════════════════════
  // Helpers de Componentes Visuais do Modal
  // ══════════════════════════════════════════════

  Future<void> _showAppModal({
    required String title,
    required String subtitle,
    required List<Widget> children,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 44,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  title,
                  style: AppTypography.headlineMedium.copyWith(
                    fontSize: 18,
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: const TextStyle(
                    color: AppColors.textTertiary,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 16),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(context).size.height * 0.55,
                  ),
                  child: ListView(shrinkWrap: true, children: children),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSettingsItem({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      leading: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(icon, color: AppColors.primary, size: 20),
      ),
      title: Text(
        title,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w600,
          fontSize: 14,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: const TextStyle(color: AppColors.textTertiary, fontSize: 12),
      ),
      trailing: const Icon(
        Icons.arrow_forward_ios_rounded,
        color: Colors.white38,
        size: 14,
      ),
      onTap: onTap,
    );
  }

  Widget _buildSelectableTile({
    IconData? icon,
    Widget? customLeading,
    required String title,
    required String subtitle,
    required bool isSelected,
    String? badge,
    Color? badgeColor,
    required VoidCallback onTap,
  }) {
    final effectiveBadgeColor = badgeColor ?? AppColors.primary;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: isSelected
            ? AppColors.primary.withValues(alpha: 0.12)
            : Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isSelected
              ? AppColors.primary.withValues(alpha: 0.5)
              : Colors.white.withValues(alpha: 0.06),
        ),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
        leading:
            customLeading ??
            Icon(
              icon ?? Icons.check_circle_rounded,
              color: isSelected ? AppColors.primary : Colors.white70,
              size: 22,
            ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                title,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                  color: isSelected ? AppColors.primary : Colors.white,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: effectiveBadgeColor.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    color: effectiveBadgeColor,
                    fontSize: 9,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ],
        ),
        subtitle: Text(
          subtitle,
          style: const TextStyle(color: AppColors.textTertiary, fontSize: 12),
        ),
        trailing: isSelected
            ? const Icon(
                Icons.check_circle_rounded,
                color: AppColors.primary,
                size: 20,
              )
            : null,
        onTap: onTap,
      ),
    );
  }
}
