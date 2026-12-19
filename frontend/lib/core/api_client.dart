import 'package:cineseed_shared/cineseed_shared.dart';
import 'package:dio/dio.dart';

import 'debug_log.dart';
import 'visitor.dart';

/// One selectable audio track from `/api/hls/<hash>/audio-tracks`. The muxed
/// HLS manifest carries no hls.js audio renditions, so the player's language
/// menu is sourced here and switched by reloading the master with `?a=<order>`.
class AudioTrackInfo {
  const AudioTrackInfo({
    required this.order,
    required this.label,
    this.language,
    this.isDefault = false,
  });

  final int order;
  final String label;
  final String? language;
  final bool isDefault;

  factory AudioTrackInfo.fromJson(Map<String, dynamic> j) {
    final order = j['order'] as int;
    return AudioTrackInfo(
      order: order,
      label: (j['label'] as String?) ?? 'Audio ${order + 1}',
      language: j['language'] as String?,
      isDefault: (j['isDefault'] as bool?) ?? false,
    );
  }
}

/// The tracker returned no results but a page of its own (e.g. an outage
/// notice); [body] is that page, shown to the user as-is.
class TrackerError implements Exception {
  const TrackerError(this.message, this.body);

  final String message;
  final String body;

  @override
  String toString() => message;
}

/// Sent on every call so the activity log can tell a bundle older than the
/// name gate (no header) from a current one whose visitor has no name.
const _build = 'name-gate';

/// Thin HTTP wrapper around the Cineseed backend.
class ApiClient {
  final Dio _dio;
  final String baseUrl;

  ApiClient(this.baseUrl) : _dio = Dio(BaseOptions(baseUrl: baseUrl)) {
    _dio.interceptors.add(_DebugLogInterceptor());
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          options.headers['x-cineseed-build'] = _build;
          final name = Visitor.name;
          if (name != null) {
            options.headers['x-cineseed-user'] = Uri.encodeComponent(name);
          }
          handler.next(options);
        },
      ),
    );
  }

  /// Stream id: the torrent hash, suffixed with `.<fileIndex>` to address one
  /// file inside a multi-file torrent (a season pack). A bare hash means the
  /// torrent's primary — largest — video, which is the whole story for the
  /// single-video torrents most releases are.
  ///
  /// The index goes in the path rather than a query parameter because the HLS
  /// playlists the backend serves reference their segments relatively: hls.js
  /// resolves those against the playlist URL and would drop a query string.
  static String streamId(String hash, int? fileIndex) =>
      fileIndex == null ? hash : '$hash.$fileIndex';

  /// Throws [TrackerError] when the tracker answered with something other than
  /// results (the backend's 502).
  Future<List<TorrentResult>> search(String query) =>
      _results('/api/search', {'q': query});

  /// Every release of one TMDB title on the tracker, whatever was searched.
  Future<List<TorrentResult>> releases(MediaType type, int tmdbId) =>
      _results('/api/releases/${type.toJson()}/$tmdbId');

  Future<List<TorrentResult>> _results(
    String path, [
    Map<String, dynamic>? query,
  ]) async {
    final Response<dynamic> res;
    try {
      res = await _dio.get(path, queryParameters: query);
    } on DioException catch (e) {
      final data = e.response?.data;
      if (e.response?.statusCode == 502 && data is Map) {
        throw TrackerError(data['error'] as String, data['body'] as String);
      }
      rethrow;
    }
    return (res.data as List)
        .map((e) => TorrentResult.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// This year's films on C411 (last year's too from January to March), for
  /// the Suggestions tab to sort.
  Future<List<FilmSuggestion>> suggestions() async {
    final res = await _dio.get('/api/suggestions');
    return (res.data as List)
        .map((e) => FilmSuggestion.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  Future<void> addTorrent(String infoHash) =>
      _dio.post('/api/torrents', data: {'hash': infoHash});

  Future<List<TorrentState>> listTorrents() async {
    final res = await _dio.get('/api/torrents');
    return (res.data as List)
        .map((e) => TorrentState.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  Future<void> start(String hash) => _dio.post('/api/torrents/$hash/start');
  Future<void> stop(String hash) => _dio.post('/api/torrents/$hash/stop');
  Future<void> reload(String hash) => _dio.post('/api/torrents/$hash/reload');
  Future<void> remove(String hash) => _dio.post('/api/torrents/$hash/remove');

  /// The torrent's video files with per-file progress and S3 state. More than
  /// one means the user picks which to watch before anything plays.
  Future<TorrentFiles> torrentFiles(
    String hash, {
    CancelToken? cancelToken,
  }) async {
    final res = await _dio.get(
      '/api/torrents/$hash/files',
      cancelToken: cancelToken,
    );
    return TorrentFiles.fromJson((res.data as Map).cast<String, dynamic>());
  }

  Future<String> streamUrl(String hash, {int? fileIndex}) async {
    final res = await _dio.get('/api/stream/${streamId(hash, fileIndex)}');
    return StreamLink.fromJson((res.data as Map).cast<String, dynamic>()).url;
  }

  /// `/api/stream` status: `ready` means playable via HLS (on S3, or enough of
  /// the local copy is downloaded: seconds after it starts). `mode` says
  /// where `url`, the direct link for the copy-to-VLC button, points: `s3` or
  /// `local`.
  /// [startProgress]: while not [ready], how much of what the player needs to
  /// start is downloaded, 0..1 (null when unknown).
  Future<({String url, String mode, bool ready, double? startProgress})>
  streamStatus(String hash, {int? fileIndex, CancelToken? cancelToken}) async {
    final res = await _dio.get(
      '/api/stream/${streamId(hash, fileIndex)}',
      cancelToken: cancelToken,
    );
    final m = (res.data as Map).cast<String, dynamic>();
    return (
      url: (m['url'] as String?) ?? '',
      mode: (m['mode'] as String?) ?? '',
      ready: (m['ready'] as bool?) ?? false,
      startProgress: (m['startProgress'] as num?)?.toDouble(),
    );
  }

  /// Absolute URL of the live HLS master playlist for the in-app player.
  /// [audioOrder] selects which audio track the muxed variant embeds (the
  /// player reloads this URL with a new order to switch language).
  /// [viewer] gets this viewer its own ffmpeg on the backend: [Visitor.id], or
  /// the room id when watching together (one stream for the whole room).
  String hlsMasterUrl(
    String hash, {
    int? fileIndex,
    int? audioOrder,
    required String viewer,
  }) => Uri.parse('$baseUrl/api/hls/${streamId(hash, fileIndex)}/master.m3u8')
      .replace(queryParameters: {'a': ?audioOrder?.toString(), 'v': viewer})
      .toString();

  /// Why the backend refuses to stream this file over HLS (its 409 `reason`),
  /// or null if it doesn't say. Asked after the player failed to load the
  /// master playlist: hls.js doesn't pass the response body on.
  Future<String?> hlsRefusal(String hash, {int? fileIndex}) async {
    final res = await _dio.get(
      '/api/hls/${streamId(hash, fileIndex)}/master.m3u8',
      options: Options(validateStatus: (_) => true),
    );
    final data = res.data;
    return res.statusCode == 409 && data is Map
        ? data['reason'] as String?
        : null;
  }

  /// Audio tracks for one file's HLS stream (for the player's language menu).
  Future<List<AudioTrackInfo>> audioTracks(
    String hash, {
    int? fileIndex,
    CancelToken? cancelToken,
  }) async {
    final res = await _dio.get(
      '/api/hls/${streamId(hash, fileIndex)}/audio-tracks',
      cancelToken: cancelToken,
    );
    return (res.data as List)
        .map((e) => AudioTrackInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// Backend runtime config. `debugMode` mirrors the server's `CINESEED_DEBUG`
  /// and, when true, turns on the frontend's verbose logging. Best-effort: a
  /// missing/old backend (no `/api/config`) yields `false`.
  Future<bool> fetchDebugMode() async {
    final res = await _dio.get('/api/config');
    return ((res.data as Map)['debugMode'] as bool?) ?? false;
  }

  /// Makes a watch-together room for [stream] (a stream id); returns its id.
  Future<String> createRoom(String stream) async {
    final res = await _dio.post('/api/rooms', data: {'stream': stream});
    return (res.data as Map)['id'] as String;
  }

  /// WebSocket URL of room [id]. Same-origin in prod (empty [baseUrl]), so the
  /// page's own origin is used; otherwise the backend's, with the scheme
  /// switched to ws(s).
  String roomSocketUrl(String id) {
    final base = Uri.parse(baseUrl.isEmpty ? Uri.base.origin : baseUrl);
    return base
        .replace(
          scheme: base.scheme == 'https' ? 'wss' : 'ws',
          path: '/api/rooms/$id/ws',
        )
        .toString();
  }

  Future<String> downloadUrl(String hash, {int? fileIndex}) async {
    final res = await _dio.get('/api/download/${streamId(hash, fileIndex)}');
    return (res.data as Map)['url'] as String;
  }

  /// TMDB metadata for a movie or TV show, picking the endpoint by [type].
  /// Returns `null` if the backend isn't configured (404), the id is unknown to
  /// TMDB, or the release isn't a movie/TV title ([MediaType.other] → no call).
  Future<TmdbMovie?> tmdbTitle(MediaType type, int id) async {
    final path = switch (type) {
      MediaType.movie => '/api/tmdb/movie/$id',
      MediaType.tv => '/api/tmdb/tv/$id',
      MediaType.other => null,
    };
    if (path == null) return null;
    try {
      final res = await _dio.get(path);
      return TmdbMovie.fromJson((res.data as Map).cast<String, dynamic>());
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }
}

/// Logs every Dio request/response/error to the browser console when debug mode
/// is on (no-op otherwise). The 2 s polls (`/api/torrents` — the library, and
/// `/api/torrents/<hash>/files` — the file picker) are excluded to keep the log
/// readable. NB: HLS playlist/segment traffic goes through hls.js (XHR), not
/// Dio — those are logged by the player fork instead.
class _DebugLogInterceptor extends Interceptor {
  static const _excluded = '/api/torrents';

  bool _skip(String? path) => path != null && path.startsWith(_excluded);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (!_skip(options.path)) {
      DebugLog.log('NET', '→ ${options.method} ${options.uri}');
    }
    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    if (!_skip(response.requestOptions.path)) {
      DebugLog.log(
        'NET',
        '← ${response.statusCode} ${response.requestOptions.uri}',
      );
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (!_skip(err.requestOptions.path)) {
      final what = err.type == DioExceptionType.cancel
          ? 'CANCELLED'
          : '${err.response?.statusCode ?? ''} ${err.type.name} ${err.message ?? ''}';
      DebugLog.log('NET', '✗ ${err.requestOptions.uri} — $what');
    }
    handler.next(err);
  }
}
