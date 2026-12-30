import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/config/theme/app_colors.dart';
import '../../../../core/platform/app_platform_services.dart';

/// Painel de transmissão em 1 clique dentro do próprio player Flutter.
/// Exibe TVs descobertas (Google Cast, DLNA, Roku e CiNey TV) e controles remotos.
class CastControlSheet extends StatefulWidget {
  const CastControlSheet({
    super.key,
    required this.title,
    required this.devices,
    required this.castState,
    required this.mediaReady,
    required this.hasCineyTvAccount,
    required this.onRefresh,
    required this.onSelectDevice,
    required this.onSendToCineyTv,
    required this.onOpenAssistedMode,
    required this.onCommand,
    this.onChangeServer,
  });

  final String title;
  final ValueNotifier<List<CastDeviceInfo>> devices;
  final ValueNotifier<Map<String, dynamic>> castState;
  final ValueNotifier<bool> mediaReady;
  final bool hasCineyTvAccount;
  final Future<void> Function() onRefresh;
  /// Retorna `null` em caso de sucesso, ou mensagem de erro amigável.
  final Future<String?> Function(CastDeviceInfo device) onSelectDevice;
  final Future<bool> Function() onSendToCineyTv;
  final Future<void> Function() onOpenAssistedMode;
  final Future<void> Function(String action, {int? positionMs}) onCommand;
  final VoidCallback? onChangeServer;

  static String? formatQuality(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final parts = <String>[];
    final resMatch = RegExp(r'resolution=(\d{1,5})x(\d{1,5})').firstMatch(raw);
    if (resMatch != null) {
      parts.add('${resMatch.group(2)}p');
    }
    final bwMatch = RegExp(r'bandwidth=(\d+)kbps').firstMatch(raw);
    if (bwMatch != null) {
      final kbps = int.tryParse(bwMatch.group(1)!);
      if (kbps != null && kbps > 0) {
        parts.add(
          kbps >= 1000
              ? '${(kbps / 1000).toStringAsFixed(1)} Mbps'
              : '$kbps kbps',
        );
      }
    }
    return parts.isEmpty ? null : parts.join(' • ');
  }

  @override
  State<CastControlSheet> createState() => _CastControlSheetState();
}

class _CastControlSheetState extends State<CastControlSheet> {
  String? _connectingId;
  bool _refreshing = false;
  String? _feedback;

  String _formatMs(int ms) {
    final totalSeconds = (ms / 1000).floor().clamp(0, 864000);
    final h = totalSeconds ~/ 3600;
    final m = (totalSeconds % 3600) ~/ 60;
    final s = totalSeconds % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '${two(h)}:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  IconData _protocolIcon(String protocol) => switch (protocol) {
    'google_cast' => Icons.cast_rounded,
    'dlna' => Icons.tv_rounded,
    'roku' => Icons.connected_tv_rounded,
    'ciney_tv' => Icons.live_tv_rounded,
    _ => Icons.tv_rounded,
  };

  Future<void> _handleRefresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _feedback = null;
    });
    try {
      await widget.onRefresh();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _handleDeviceTap(CastDeviceInfo device) async {
    if (_connectingId != null) return;
    setState(() {
      _connectingId = device.id;
      _feedback = null;
    });
    try {
      final errorMessage = await widget.onSelectDevice(device);
      if (mounted && errorMessage != null) {
        setState(() => _feedback = errorMessage);
      }
    } finally {
      if (mounted) setState(() => _connectingId = null);
    }
  }

  Future<void> _handleCommand(String action, {int? positionMs}) async {
    try {
      await widget.onCommand(action, positionMs: positionMs);
      if (mounted && _feedback != null) setState(() => _feedback = null);
    } catch (_) {
      if (mounted) {
        setState(() {
          _feedback = action == 'play' || action == 'seek'
              ? 'Reabra a fonte ou troque de servidor para continuar.'
              : 'Não foi possível enviar o comando para a TV.';
        });
      }
    }
  }

  Future<void> _handleCineyTvTap() async {
    if (_connectingId != null) return;
    setState(() {
      _connectingId = 'ciney_tv';
      _feedback = null;
    });
    try {
      final ok = await widget.onSendToCineyTv();
      if (mounted && ok) {
        Navigator.of(context).pop();
      } else if (mounted) {
        setState(() => _feedback = 'Falha ao enviar para o app CiNey TV.');
      }
    } finally {
      if (mounted) setState(() => _connectingId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF141418),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Icon(Icons.cast_connected_rounded, color: AppColors.primary),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Transmitir para TV',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: _refreshing ? null : _handleRefresh,
                      tooltip: 'Procurar TVs',
                      icon: _refreshing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: AppColors.primary,
                              ),
                            )
                          : const Icon(Icons.refresh_rounded, color: Colors.white70),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ValueListenableBuilder<bool>(
                  valueListenable: widget.mediaReady,
                  builder: (context, ready, _) {
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: (ready ? Colors.green : Colors.amber).withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: (ready ? Colors.green : Colors.amber).withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            ready ? Icons.check_circle_rounded : Icons.hourglass_top_rounded,
                            size: 16,
                            color: ready ? Colors.greenAccent : Colors.amberAccent,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              ready
                                  ? 'Vídeo pronto — toque na TV para transmitir direto.'
                                  : 'Aguardando o vídeo carregar para transmissão em 1 toque.',
                              style: TextStyle(
                                color: ready ? Colors.greenAccent : Colors.amberAccent,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                const SizedBox(height: 12),
                ValueListenableBuilder<Map<String, dynamic>>(
                  valueListenable: widget.castState,
                  builder: (context, state, _) {
                    final status = (state['state'] as String? ?? 'idle').toLowerCase();
                    final active = status != 'idle' && status != 'unavailable';
                    if (!active) return const SizedBox.shrink();
                    final rawName = state['deviceName'] as String?;
                    final isResolving = status == 'resolving';
                    final isError = status == 'error';
                    final isPlaying = status == 'playing';
                    final isBuffering = status == 'buffering' || status == 'resolving' || status == 'loading';
                    final controlsEnabled = !isResolving && !isError;
                    final headerText = isResolving
                        ? (rawName != null ? 'Conectando a $rawName...' : 'Conectando...')
                        : (rawName ?? (isError ? 'Falha na conexão' : 'TV conectada'));
                    final posMs = (state['positionMs'] as num?)?.toInt() ?? 0;
                    final durMs = (state['durationMs'] as num?)?.toInt() ?? 0;
                    final errorCode = state['error'] as String?;
                    final quality = CastControlSheet.formatQuality(
                      state['quality'] as String?,
                    );

                    return Container(
                      margin: const EdgeInsets.only(bottom: 14),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: AppColors.primary.withValues(alpha: 0.4)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.cast_connected_rounded, color: AppColors.primary, size: 18),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  headerText,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                    fontSize: 14,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (isBuffering)
                                const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.primary),
                                ),
                            ],
                          ),
                          if (errorCode != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              errorCode == 'source_access_denied'
                                  ? 'O servidor bloqueou o acesso direto. Reabra ou troque de servidor.'
                                  : 'Falha na transmissão ($errorCode).',
                              style: const TextStyle(color: Colors.redAccent, fontSize: 12),
                            ),
                          ],
                          const SizedBox(height: 8),
                          Text(
                            durMs > 0
                                ? '${_formatMs(posMs)} / ${_formatMs(durMs)}'
                                : _formatMs(posMs),
                            style: const TextStyle(color: Colors.white70, fontSize: 12),
                            textAlign: TextAlign.center,
                          ),
                          if (quality != null) ...[
                            const SizedBox(height: 4),
                            Text(
                              'Qualidade solicitada: $quality',
                              style: const TextStyle(color: Colors.white60, fontSize: 12),
                              textAlign: TextAlign.center,
                            ),
                          ],
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              IconButton(
                                tooltip: 'Voltar 10s',
                                onPressed: controlsEnabled
                                    ? () => unawaited(
                                        _handleCommand(
                                          'seek',
                                          positionMs: (posMs - 10000).clamp(
                                            0,
                                            864000000,
                                          ),
                                        ),
                                      )
                                    : null,
                                icon: Icon(
                                  Icons.replay_10_rounded,
                                  color: controlsEnabled ? Colors.white : Colors.white24,
                                ),
                              ),
                              const SizedBox(width: 8),
                              IconButton.filled(
                                style: IconButton.styleFrom(backgroundColor: AppColors.primary),
                                tooltip: isPlaying ? 'Pausar' : 'Reproduzir',
                                onPressed: controlsEnabled
                                    ? () => unawaited(
                                        _handleCommand(isPlaying ? 'pause' : 'play'),
                                      )
                                    : null,
                                icon: Icon(
                                  isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                  color: Colors.black,
                                ),
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                tooltip: 'Avançar 10s',
                                onPressed: controlsEnabled
                                    ? () => unawaited(
                                        _handleCommand(
                                          'seek',
                                          positionMs: durMs > 0
                                              ? (posMs + 10000).clamp(0, durMs)
                                              : posMs + 10000,
                                        ),
                                      )
                                    : null,
                                icon: Icon(
                                  Icons.forward_10_rounded,
                                  color: controlsEnabled ? Colors.white : Colors.white24,
                                ),
                              ),
                              const SizedBox(width: 12),
                              IconButton(
                                tooltip: 'Parar transmissão',
                                onPressed: () => unawaited(_handleCommand('stop')),
                                icon: const Icon(Icons.stop_circle_outlined, color: Colors.redAccent),
                              ),
                            ],
                          ),
                          if (widget.onChangeServer != null) ...[
                            const SizedBox(height: 4),
                            TextButton.icon(
                              onPressed: () {
                                Navigator.of(context).pop();
                                widget.onChangeServer?.call();
                              },
                              icon: const Icon(Icons.dns_rounded, size: 16),
                              label: const Text('Trocar servidor'),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
                if (_feedback != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(
                      _feedback!,
                      style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
                    ),
                  ),
                const Text(
                  'TVs disponíveis',
                  style: TextStyle(color: Colors.white60, fontSize: 12, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                if (widget.hasCineyTvAccount)
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    tileColor: Colors.white.withValues(alpha: 0.05),
                    leading: const Icon(Icons.live_tv_rounded, color: AppColors.primary),
                    title: const Text('CiNey TV (esta conta)', style: TextStyle(color: Colors.white)),
                    subtitle: const Text(
                      'Abre direto no app da sua TV sem relay',
                      style: TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                    trailing: _connectingId == 'ciney_tv'
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.primary),
                          )
                        : const Icon(Icons.send_rounded, color: Colors.white70, size: 18),
                    onTap: _connectingId == null ? _handleCineyTvTap : null,
                  ),
                if (widget.hasCineyTvAccount) const SizedBox(height: 8),
                ValueListenableBuilder<List<CastDeviceInfo>>(
                  valueListenable: widget.devices,
                  builder: (context, list, _) {
                    if (list.isEmpty) {
                      return Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.04),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Row(
                          children: [
                            SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white54,
                              ),
                            ),
                            SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Procurando Google Cast, Roku e Smart TVs na mesma rede Wi-Fi...',
                                style: TextStyle(color: Colors.white60, fontSize: 13),
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    return Column(
                      children: [
                        for (final device in list)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              tileColor: device.connected
                                  ? AppColors.primary.withValues(alpha: 0.14)
                                  : Colors.white.withValues(alpha: 0.05),
                              leading: Icon(
                                _protocolIcon(device.protocol),
                                color: device.connected ? AppColors.primary : Colors.white70,
                              ),
                              title: Text(
                                device.name,
                                style: const TextStyle(color: Colors.white),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                device.connected
                                    ? '${device.protocolLabel} • Conectada'
                                    : device.protocolLabel,
                                style: TextStyle(
                                  color: device.connected ? AppColors.primary : Colors.white54,
                                  fontSize: 12,
                                ),
                              ),
                              trailing: _connectingId == device.id
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: AppColors.primary,
                                      ),
                                    )
                                  : const Icon(Icons.chevron_right_rounded, color: Colors.white54),
                              onTap: _connectingId == null ? () => _handleDeviceTap(device) : null,
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(context).pop();
                    unawaited(widget.onOpenAssistedMode());
                  },
                  icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                  label: const Text('Abrir modo assistido (se precisar de verificação)'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(vertical: 12),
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
