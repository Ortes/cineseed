import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hls_remux/hls_remux.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_cors_headers/shelf_cors_headers.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_static/shelf_static.dart';

import 'api.dart';
import 'config.dart';
import 'database.dart';
import 'media/torrent_media_resolver.dart';
import 'question.dart';
import 'rooms.dart';
import 'storage/s3_offloader.dart';
import 'storage/s3_signer.dart';
import 'torrent/torrent_client.dart';
import 'torrent/transmission_client.dart';
import 'tracker/c411_catalog.dart';
import 'tracker/torznab_tracker.dart';
import 'tracker/tracker_connector.dart';
import 'tracker/tmdb_client.dart';

/// A running Cineseed server. [close] stops accepting connections, kills every
/// live ffmpeg producer (+ its temp dir) and stops the range proxy.
class CineseedServer {
  CineseedServer._(this.http, this._onClose);

  final HttpServer http;
  final Future<void> Function() _onClose;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _onClose();
}

/// Wires the tracker + torrent client + storage into a shelf handler and
/// serves it.
///
/// Every dependency defaults to the implementation [config] describes; pass
/// one to swap it (another torrent client, indexer, …) without forking.
/// Without S3 ([s3] null and none in [config]) films stay on the local disk.
Future<CineseedServer> startServer(
  Config config, {
  TrackerConnector? tracker,
  TorrentClient? client,
  S3Signer? s3,
  TmdbClient? tmdb,
}) async {
  Log.prefix = 'cineseed';
  Log.enabled = config.debug;
  if (config.debug) {
    Log.d('boot', 'CINESEED_DEBUG on: verbose logging + segments kept on disk');
  }

  tracker ??= TorznabTracker(
    baseUrl: config.trackerBaseUrl,
    apiKey: config.trackerApiKey,
  );
  client ??= TransmissionClient(
    url: config.transmissionUrl,
    user: config.transmissionUser,
    pass: config.transmissionPass,
  );
  final s3Config = config.s3;
  final signer =
      s3 ??
      (s3Config == null
          ? null
          : S3Signer(
              endpoint: s3Config.endpoint,
              region: s3Config.region,
              bucket: s3Config.bucket,
              accessKey: s3Config.accessKey,
              secretKey: s3Config.secretKey,
              defaultTtl: config.streamUrlTtl,
            ));
  Log.w(
    'boot',
    signer == null
        ? 'storage: local disk only (no S3 configured)'
        : 'storage: S3 offload, post-upload dir ${config.downloadDir}',
  );
  final offload = signer == null
      ? null
      : S3Offloader(
          client: client,
          signer: signer,
          postUploadDir: config.downloadDir,
        );
  // Serves local files to ffmpeg for HLS: always without S3, and with S3
  // until a file has landed there (it plays while downloading).
  final localFiles = LocalRangeServer();
  await localFiles.start();
  tmdb ??= (config.tmdbApiKey != null && config.tmdbApiKey!.isNotEmpty)
      ? TmdbClient(apiKey: config.tmdbApiKey!)
      : null;

  // Live HLS: bounded ffmpeg pool + caching range proxy + per-file session
  // cache + segment generator.
  final pool = TranscodePool(config.hlsMaxTranscodes);
  final proxy = S3RangeProxy(
    chunkSize: config.hlsProxyChunkMb << 20,
    readAheadChunks: config.hlsProxyReadahead,
    maxCacheBytes: config.hlsProxyCacheMb << 20,
    maxServeBytes: config.hlsProxyMaxServeMb << 20,
    maxConcurrent: config.hlsProxyMaxConcurrent,
    debug: config.debug,
  );
  await proxy.start();
  // Continuous per-session video producer (Jellyfin-style): one ffmpeg per
  // session stream-copies the video into fMP4 segments on disk, preserving
  // open-GOP leading pictures so playback is gapless.
  final producerManager = ProducerManager(
    config: ProducerConfig(
      ffmpegBin: config.ffmpegBin,
      tempRoot:
          config.hlsProducerTemp ?? '${Directory.systemTemp.path}/cineseed_hls',
      targetSeconds: config.hlsSegmentSeconds,
      throttleAheadSegments: config.hlsThrottleAhead,
      debug: config.debug,
    ),
    maxProducers: config.hlsMaxSessions,
  );
  await producerManager
      .sweepStaleTempDirs(); // clean leftovers from a prior run
  final segments = SegmentGenerator(
    pool: pool,
    producerManager: producerManager,
    ffmpegBin: config.ffmpegBin,
    audioBitrate: config.hlsAudioBitrate,
    debug: config.debug,
  );
  final hls = HlsSessionManager(
    resolver: TorrentMediaResolver(
      client: client,
      signer: signer,
      ttl: Duration(seconds: config.streamUrlTtl),
      downloadDir: config.downloadDir,
      incompleteDir: config.incompleteDir,
    ),
    proxy: proxy,
    localFiles: localFiles,
    ffprobeBin: config.ffprobeBin,
    targetSegmentSeconds: config.hlsSegmentSeconds,
    idleTtl: Duration(seconds: config.hlsSessionIdleTtl),
    maxSessions: config.hlsMaxSessions,
    // Pre-warm the video init (and thus master CODECS) while the proxy cache is
    // hot, so the first master.m3u8 request doesn't pay the ffmpeg open cost.
    onReady: (s) => segments.videoInit(s),
    // Kill the live producer when a session is evicted (TTL).
    onEvict: (hash) => producerManager.killSession(hash),
  );
  // Release idle sessions (producer + proxy chunks) on a timer, not only as a
  // side effect of an incoming request.
  hls.startSweeping();

  final dataDir = config.dataDir;
  final db = dataDir == null
      ? CineseedDb.memory()
      : CineseedDb.open(
          '${(Directory(dataDir)..createSync(recursive: true)).path}/cineseed.db',
        );
  // Suggestions read C411's own site API, beside its Torznab feed.
  final catalog = Uri.parse(config.trackerBaseUrl).host == 'c411.org'
      ? C411Catalog(
          baseUrl: config.trackerBaseUrl,
          apiKey: config.trackerApiKey,
        )
      : null;
  final rooms = RoomService()..startSweeping();
  final api = buildApiRouter(
    rooms: rooms,
    tracker: tracker,
    catalog: catalog,
    db: db,
    client: client,
    offload: offload,
    downloadDir: config.downloadDir,
    incompleteDir: config.incompleteDir,
    hls: hls,
    segments: segments,
    tmdb: tmdb,
    adminToken: config.adminToken,
    debug: config.debug,
  );
  final root = Router();
  addQuestionRoutes(root, db: db, askWho: config.askWhoSentLink);
  root.mount('/api', api.router.call);

  // Static Flutter web build (prod). During local testing the frontend runs
  // separately, so this just 404s if there's no build.
  final publicExists = Directory(config.publicDir).existsSync();
  final Handler staticHandler = publicExists
      ? createStaticHandler(config.publicDir, defaultDocument: 'index.html')
      : (Request req) => Response.notFound('No web build on this instance.');

  // SPA fallback: any non-API 404 is served as index.html so go_router can
  // handle client-side routing for deep-linked URLs like /watch/:hash.
  final indexFile = File('${config.publicDir}/index.html');
  FutureOr<Response> spaFallback(Request req) {
    final path = req.url.path;
    if (path == 'api' ||
        path.startsWith('api/') ||
        !publicExists ||
        !indexFile.existsSync()) {
      return Response.notFound('Not found.');
    }
    return Response.ok(
      indexFile.readAsBytesSync(),
      headers: {'content-type': 'text/html; charset=utf-8'},
    );
  }

  final web = _webCaching(
    _hashedFiles(config.publicDir),
    Cascade().add(staticHandler).add(spaFallback).handler,
  );

  final handler = const Pipeline()
      .addMiddleware(logRequests())
      // Private site: keep every page, API response and media file out of
      // search engines.
      .addMiddleware(
        createMiddleware(
          responseHandler: (res) =>
              res.change(headers: {'x-robots-tag': 'noindex, nofollow'}),
        ),
      )
      .addMiddleware(
        corsHeaders(
          headers: {
            'Access-Control-Allow-Headers':
                'accept,accept-encoding,authorization,content-type,dnt,origin,'
                'user-agent,x-cineseed-user,x-cineseed-build',
          },
        ),
      )
      .addHandler(Cascade().add(root.call).add(web).handler);

  final server = await io.serve(handler, InternetAddress.anyIPv4, config.port);

  return CineseedServer._(server, () async {
    await server.close(force: true);
    api.dispose();
    rooms.dispose();
    db.close();
    hls.dispose();
    await producerManager.killAll();
    await proxy.stop();
    await localFiles.stop();
  });
}

/// Paths (relative to [publicDir]) that `flutter build web --web-content-hash`
/// put a content hash in, per its precache_manifest.json.
Set<String> _hashedFiles(String publicDir) {
  final manifest = File('$publicDir/precache_manifest.json');
  if (!manifest.existsSync()) return const {};
  final entries = (jsonDecode(manifest.readAsStringSync()) as Map)['entries'];
  return {
    for (final e in (entries as List).cast<Map<String, dynamic>>())
      if (e['urlHashed'] == true) e['url'] as String,
  };
}

/// Hashed files never change: cache them for a year. Everything else
/// (index.html, flutter_bootstrap.js, the SPA fallback…) revalidates on every
/// load, so a deploy reaches each visitor on their next page load.
Handler _webCaching(Set<String> hashed, Handler inner) => (Request req) async {
  final res = await inner(req);
  return res.change(
    headers: {
      'cache-control': hashed.contains(req.url.path)
          ? 'public, max-age=31536000, immutable'
          : 'no-cache',
    },
  );
};
