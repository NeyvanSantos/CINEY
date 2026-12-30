import 'dart:convert';

import '../../../plugin_engine/models/stream_source.dart';

/// Mídia HTTP(S) direta observada na própria sessão da WebView mobile
/// para permitir transmissão imediata em 1 toque sem abrir uma segunda WebView.
class CastMediaCandidate {
  const CastMediaCandidate({
    required this.url,
    required this.mimeType,
    required this.referer,
    this.headers = const {},
  });

  final String url;
  final String mimeType;
  final String referer;
  final Map<String, String> headers;

  bool get isM3U8 =>
      mimeType == 'application/vnd.apple.mpegurl' ||
      mimeType == 'application/x-mpegurl' ||
      url.toLowerCase().contains('.m3u8');

  static bool _isHttpUrl(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty;
  }

  static CastMediaCandidate? tryParse(String message) {
    if (message.length > 32768) return null;
    try {
      final data = jsonDecode(message);
      if (data is! Map || data['event'] != 'castMedia') return null;
      final url = data['url'];
      final referer = data['referer'];
      final rawMime = data['mimeType'];
      if (url is! String ||
          referer is! String ||
          !_isHttpUrl(url) ||
          !_isHttpUrl(referer)) {
        return null;
      }
      final mime = _normalizeMime(url, rawMime is String ? rawMime : null);
      if (mime == null) return null;

      final headers = <String, String>{};
      final supplied = data['headers'];
      if (supplied is Map) {
        for (final entry in supplied.entries) {
          final key = entry.key.toString().toLowerCase();
          final value = entry.value;
          if ((key == 'authorization' || key.startsWith('x-')) &&
              RegExp(r'^[a-z0-9-]+$').hasMatch(key) &&
              value is String &&
              value.length <= 4096 &&
              !value.contains(RegExp(r'[\r\n]'))) {
            headers[key] = value;
          }
        }
      }
      return CastMediaCandidate(
        url: url,
        mimeType: mime,
        referer: referer,
        headers: headers,
      );
    } on FormatException {
      return null;
    }
  }

  static String? _normalizeMime(String url, String? raw) {
    final clean = raw?.split(';').first.trim().toLowerCase();
    switch (clean) {
      case 'application/vnd.apple.mpegurl':
      case 'application/x-mpegurl':
      case 'hls':
        return 'application/vnd.apple.mpegurl';
      case 'application/dash+xml':
      case 'video/mp4':
      case 'video/webm':
        return clean;
    }
    final lower = url.toLowerCase();
    if (RegExp(r'\.m3u8(?:[?#]|$)').hasMatch(lower)) {
      return 'application/vnd.apple.mpegurl';
    }
    if (RegExp(r'\.mpd(?:[?#]|$)').hasMatch(lower)) {
      return 'application/dash+xml';
    }
    if (RegExp(r'\.mp4(?:[?#]|$)').hasMatch(lower)) {
      return 'video/mp4';
    }
    if (RegExp(r'\.webm(?:[?#]|$)').hasMatch(lower)) {
      return 'video/webm';
    }
    return null;
  }

  StreamSource toDirectSource(StreamSource provider) {
    final refererUri = Uri.parse(referer);
    return StreamSource(
      url: url,
      server: provider.server,
      quality: provider.quality,
      priority: provider.priority,
      audioType: provider.audioType,
      subtitles: provider.subtitles,
      isM3U8: isM3U8,
      isDirect: true,
      isEmbed: false,
      headers: {
        ...headers,
        'Referer': referer,
        'Origin': refererUri.origin,
      },
    );
  }
}
