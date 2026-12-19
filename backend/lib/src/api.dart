import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cineseed_shared/cineseed_shared.dart';
import 'package:hls_remux/hls_remux.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';

import 'database.dart';
import 'rooms.dart';
import 'storage/s3_offloader.dart';
import 'torrent/local_file.dart';
import 'torrent/stream_id.dart';
import 'torrent/torrent_client.dart';
import 'torrent/torrent_local_file.dart';
import 'tracker/c411_catalog.dart';
import 'tracker/suggestions.dart';
import 'tracker/tmdb_client.dart';
import 'tracker/tracker_connector.dart';
import 'tracker/wikidata.dart';

const _contentTypes = {
  '.mkv': 'video/x-matroska',
  '.mp4': 'video/mp4',
  '.m4v': 'video/mp4',
  '.webm': 'video/webm',
  '.mov': 'video/quicktime',
  '.avi': 'video/x-msvideo',
  '.ts': 'video/mp2t',
};

/// Every video-extension file, in torrent order (falls back to all files when
/// the torrent has no recognisable video). A single-video torrent yields one
/// entry; a season pack yields one per episode — all of which must reach S3
/// before the local copy may be freed.
String _contentTypeFor(String name) {
  final lower = name.toLowerCase();
  for (final e in _contentTypes.entries) {
    if (lower.endsWith(e.key)) return e.value;
  }
  return 'application/octet-stream';
}

/// All `/api/*` routes. Mounted under `/api` by the server. [dispose] stops
/// the background S3 sweep so a closed server leaves no timer behind.
///
/// [offload] is null when S3 isn't configured: finished files then stay on the
/// local disk and are served from there, and `onS3` reports "ready to stream".
({Router router, void Function() dispose}) buildApiRouter({
  required TrackerConnector tracker,
  required TorrentClient client,
  required S3Offloader? offload,
  required String downloadDir,
  required String incompleteDir,
  required HlsSessionManager hls,
  required SegmentGenerator segments,
  TmdbClient? tmdb,
  C411Catalog? catalog,
  required CineseedDb db,
  required RoomService rooms,
  String? adminToken,
  bool debug = false,
}) {
  final r = Router();

  // Who did what: the visitor's name (the frontend sends it on every call,
  // URI-encoded) and IP, against the film.
  void log(Request req, String action, String hash, String title) {
    final name = req.headers['x-cineseed-user'];
    final forwarded = req.headers['x-forwarded-for'];
    final conn = req.context['shelf.io.connection_info'] as HttpConnectionInfo?;
    final who = name == null ? '?' : Uri.decodeComponent(name);
    // Sent on every call by current bundles, name or not: a `?` row without
    // a build came from a bundle older than the name gate.
    final build = req.headers['x-cineseed-build'] ?? 'none';
    final ua = req.headers['user-agent'] ?? '?';
    final ip =
        forwarded?.split(',').first.trim() ??
        conn?.remoteAddress.address ??
        '?';
    if (db.logActivity(
      who: who,
      ip: ip,
      action: action,
      hash: hash.toLowerCase(),
      title: title,
    )) {
      stdout.writeln(
        'activity: $who ($ip) $action "$title" build=$build ua="$ua"',
      );
    }
  }

  offload?.ensureSweep(); // boot: upload any finished-but-not-on-S3, then idle
  final suggestions = tmdb == null || catalog == null
      ? null
      : (SuggestionsCache(
          build: (tmdbIds) => recentFilms(
            catalog: catalog,
            search: (q, {year}) => tmdb.searchMovie(q, year: year),
            movie: tmdb.movie,
            tmdbIds: tmdbIds,
          ),
          allocineIds: allocineIds,
          db: db,
        )..start());

  // The activity log, for the owner only: needs ADMIN_TOKEN as `?token=`.
  r.get('/activity', (Request req) {
    if (adminToken == null || req.url.queryParameters['token'] != adminToken) {
      return _json({'error': 'not found'}, 404);
    }
    final rows = db.activity();
    final esc = const HtmlEscape();
    final body = StringBuffer(
      '<!doctype html><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width">'
      '<title>Cineseed activity</title>'
      '<style>body{font:14px system-ui;margin:16px}table{border-collapse:'
      'collapse}td,th{padding:4px 10px;text-align:left;border-bottom:1px solid'
      ' #ddd}</style><table><tr><th>When (UTC)</th><th>Who</th><th>IP</th>'
      '<th>Action</th><th>Film</th></tr>',
    );
    for (final row in rows) {
      body.write('<tr>');
      for (final k in ['at', 'who', 'ip', 'action', 'title']) {
        final v = k == 'at'
            ? row[k]!.substring(0, 16).replaceFirst('T', ' ')
            : row[k]!;
        body.write('<td>${esc.convert(v)}</td>');
      }
      body.write('</tr>');
    }
    body.write('</table>');
    return Response.ok(
      body.toString(),
      headers: {
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  });

  // Runtime config for the frontend. The web build is baked into the image, so
  // it can't read env vars — it reads `debugMode` here at startup to mirror the
  // server's CINESEED_DEBUG (turning on the frontend's verbose logging too).
  r.get('/config', (Request req) async {
    return _json({'debugMode': debug}, 200, 'no-store');
  });

  // TMDB metadata proxy (poster, overview, runtime, …). Returns 404 if the
  // backend has no TMDB_API_KEY configured.
  r.get('/tmdb/movie/<id>', (Request req, String id) async {
    if (tmdb == null) {
      return _json({'error': 'tmdb disabled (set TMDB_API_KEY)'}, 404);
    }
    final n = int.tryParse(id);
    if (n == null) return _json({'error': 'bad id'}, 400);
    final m = await tmdb.movie(n);
    if (m == null) return _json({'error': 'not found'}, 404);
    return _json(m.toJson(), 200, 'public, max-age=86400');
  });

  // TMDB TV-show metadata. Separate from /movie because TMDB's movie and TV id
  // spaces are independent — the same integer is a different title in each.
  r.get('/tmdb/tv/<id>', (Request req, String id) async {
    if (tmdb == null) {
      return _json({'error': 'tmdb disabled (set TMDB_API_KEY)'}, 404);
    }
    final n = int.tryParse(id);
    if (n == null) return _json({'error': 'bad id'}, 400);
    final m = await tmdb.tv(n);
    if (m == null) return _json({'error': 'not found'}, 404);
    return _json(m.toJson(), 200, 'public, max-age=86400');
  });

  // Search the tracker → list of results (with infoHash).
  r.get('/search', (Request req) async {
    final q = req.url.queryParameters['q'] ?? '';
    if (q.trim().isEmpty) return _json({'error': 'missing q'}, 400);
    try {
      final results = await tracker.search(
        q,
        type: req.url.queryParameters['type'],
      );
      return _json(results.map((e) => e.toJson()).toList());
    } on TrackerException catch (e) {
      stderr.writeln('search "$q": $e');
      return _json({'error': e.message, 'body': e.body}, 502);
    }
  });

  // Every release of one TMDB title (the film page).
  r.get('/releases/<type>/<id>', (Request req, String type, String id) async {
    final n = int.tryParse(id);
    final mediaType = MediaType.fromJson(type);
    if (n == null || mediaType == MediaType.other) {
      return _json({'error': 'bad type or id'}, 400);
    }
    try {
      final results = await tracker.releases(n, mediaType);
      return _json(results.map((e) => e.toJson()).toList());
    } on TrackerException catch (e) {
      stderr.writeln('releases $type/$id: $e');
      return _json({'error': e.message, 'body': e.body}, 502);
    }
  });

  // Suggestions: the films released last on C411, rebuilt daily; the frontend
  // sorts them. 404 without C411 or TMDB.
  r.get('/suggestions', (Request req) async {
    if (suggestions == null) {
      return _json({'error': 'suggestions need C411 and TMDB_API_KEY'}, 404);
    }
    return Response.ok(
      await suggestions.json(),
      headers: {
        'Content-Type': 'application/json',
        'Cache-Control': 'no-cache',
      },
    );
  });

  // Raw .torrent bytes (mostly internal/debug).
  r.get('/torrent/<hash>', (Request req, String hash) async {
    final bytes = await tracker.fetchTorrent(hash);
    return Response.ok(
      bytes,
      headers: {'Content-Type': 'application/x-bittorrent'},
    );
  });

  // For each of [indices] (files of [hash]) on the local disk, how far the
  // in-app player is from starting on it there: its header and its Cues (see
  // [TorrentLocalFile.startProgress]). Transmission fetches the first and last
  // pieces before anything else, so this is usually ready seconds after a
  // download starts — unless the Cues reach back past a short last piece. One
  // bitfield fetch for the whole torrent, none once it is complete.
  Future<Map<int, StartProgress>> localStart(
    String hash,
    TorrentStreamInfo info,
    Iterable<int> indices,
  ) async {
    final pieces = info.percentDone >= 1.0 ? null : await client.pieces(hash);
    if (info.percentDone < 1.0 && pieces == null) return {};
    final progress = <int, StartProgress>{};
    for (final i in indices) {
      final local = TorrentLocalFile.find(
        client,
        hash,
        info,
        i,
        fallbackDir: downloadDir,
        incompleteDir: incompleteDir,
        remoteDir: offload?.postUploadDir,
      );
      if (local == null) continue;
      progress[i] = pieces == null
          ? (have: 0, needed: 0, ready: true)
          : await local.startProgress(pieces);
    }
    return progress;
  }

  // Which of [indices] the in-app player can start on from the local copy.
  Future<Set<int>> startableLocally(
    String hash,
    TorrentStreamInfo info,
    Iterable<int> indices,
  ) async => {
    for (final MapEntry(:key, :value) in (await localStart(
      hash,
      info,
      indices,
    )).entries)
      if (value.ready) key,
  };

  Future<StartProgress?> localStartOf(String id, TorrentStreamInfo info) async {
    final sid = StreamId.parse(id)!;
    final index = sid.resolve(info.files)!;
    return (await localStart(sid.hash, info, [index]))[index];
  }

  // The library's Play gate. A finished torrent plays from S3 or its local
  // copy, unless files were lost; a downloading one once any of its video
  // files can start locally (a season pack then opens its file list).
  Future<bool> torrentPlayable(TorrentState s) async {
    if (s.percentDone >= 1.0) return s.onS3 || s.strandedFiles == 0;
    final info = await client.streamInfo(s.hashString);
    if (info == null || info.files.isEmpty) return false;
    final videos = videoFileIndices(info.files);
    return (await startableLocally(s.hashString, info, videos)).isNotEmpty;
  }

  // Library: live torrent state. `onS3` — whether the video file has landed on
  // S3 — gates Cast and download; `playable` gates in-app playback.
  r.get('/torrents', (Request req) async {
    final states = await client.list();
    final annotated = await Future.wait(
      states.map((s) async {
        final t = offload == null
            ? s.copyWith(onS3: s.percentDone >= 1.0)
            : s.copyWith(
                onS3: await offload.resolve(s),
                uploadProgress: offload.uploadProgress(s.hashString),
                strandedFiles: offload.strandedFiles(s.hashString),
              );
        return t.copyWith(playable: await torrentPlayable(t));
      }),
    );
    return _json(annotated.map((e) => e.toJson()).toList());
  });

  // The torrent's video files, in torrent (episode) order, each with its own
  // progress and S3 state. A multi-file torrent — a season pack — is picked from
  // here before anything is played: the file list is the only place the user can
  // choose WHICH episode to watch, and every other route addresses that choice
  // by `<hash>.<index>` (see [StreamId]).
  //
  // Polled by the picker while downloading, so the per-file HEADs are skipped
  // until the torrent is complete: uploads only start at 100%, so before that
  // every answer is known to be false without asking S3.
  r.get('/torrents/<hash>/files', (Request req, String hash) async {
    final info = await client.streamInfo(hash);
    if (info == null || info.files.isEmpty) {
      return _json({'error': 'torrent not found or no files'}, 404);
    }
    final finished = info.percentDone >= 1.0;
    final videos = videoFileIndices(info.files);
    final local = await localStart(hash, info, videos);
    final files = <TorrentFileInfo>[];
    for (final i in videos) {
      final f = info.files[i];
      final onS3 =
          finished && (offload == null || await offload.fileOnS3(f.name));
      files.add(
        TorrentFileInfo(
          index: i,
          name: f.name,
          length: f.length,
          bytesCompleted: f.bytesCompleted,
          onS3: onS3,
          playable: onS3 || (local[i]?.ready ?? false),
          startProgress: _fraction(local[i]),
        ),
      );
    }
    return _json(
      TorrentFiles(
        name: info.name,
        percentDone: info.percentDone,
        files: files,
      ).toJson(),
      200,
      'no-store',
    );
  });

  // Add: fetch the .torrent then add it STARTED (we leech).
  r.post('/torrents', (Request req) async {
    final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
    final hash = body['hash'] as String?;
    if (hash == null || hash.isEmpty) {
      return _json({'error': 'missing hash'}, 400);
    }
    final metainfo = await tracker.fetchTorrent(hash);
    await client.addTorrent(metainfo, paused: false);
    final added = await client.streamInfo(hash);
    log(req, 'added', hash, added?.name ?? hash);
    offload?.unstrand(hash); // re-fetching is exactly what un-strands a torrent
    offload?.ensureSweep(); // start the 1s poll for this download
    return _json({'ok': true});
  });

  // Control: start / stop / reload / remove.
  r.post('/torrents/<hash>/<action>', (
    Request req,
    String hash,
    String action,
  ) async {
    // Any deliberate action on a torrent may put its files back (a re-verify
    // after copying them in, a restart of a re-fetch) — re-evaluate rather than
    // trusting a verdict reached before the user intervened.
    offload?.unstrand(hash);
    switch (action) {
      case 'start':
        await client.start(hash);
      case 'stop':
        await client.stop(hash);
      case 'reload':
        await client.reload(hash);
      case 'remove':
        await client.remove(
          hash,
          deleteData: req.url.queryParameters['deleteData'] == 'true',
        );
      default:
        return _json({'error': 'unknown action'}, 404);
    }
    return _json({'ok': true});
  });

  // Resolves a stream id — `<hash>` or `<hash>.<fileIndex>`, see [StreamId] — to
  // the torrent's state plus the single file it addresses. Null when the torrent
  // is unknown, has no files, or the id names a file it doesn't have.
  Future<(TorrentStreamInfo, TorrentFile)?> resolveFile(String id) async {
    final sid = StreamId.parse(id);
    if (sid == null) return null;
    final info = await client.streamInfo(sid.hash);
    if (info == null || info.files.isEmpty) return null;
    final index = sid.resolve(info.files);
    if (index == null) return null;
    return (info, info.files[index]);
  }

  // A missing HLS session, init or segment while the file is still
  // downloading means "not downloaded that far yet": a 503, which hls.js
  // retries (it never retries a 4xx). Once the file is complete, [otherwise].
  Future<Response> unlessDownloading(String id, Response otherwise) async {
    final resolved = await resolveFile(id);
    final downloading =
        resolved != null && resolved.$2.bytesCompleted < resolved.$2.length;
    return downloading ? _json({'error': 'still downloading'}, 503) : otherwise;
  }

  // `reason` is a [HlsRefusal] code: the player explains it to the user.
  Future<Response> notReadyForHls(String id) => unlessDownloading(
    id,
    _json({'error': 'not ready for HLS', 'reason': hls.refusal(id)?.code}, 409),
  );

  // Watch together: a room is a shared playback state for one stream id
  // (see [RoomService]). Create one, then every member connects to its socket.
  r.post('/rooms', (Request req) async {
    final body = jsonDecode(await req.readAsString()) as Map;
    final stream = body['stream'];
    if (stream is! String || StreamId.parse(stream) == null) {
      return _json({'error': 'stream must be a stream id'}, 400);
    }
    final room = rooms.create(stream);
    return _json({'id': room.id, 'stream': room.stream});
  });

  r.get('/rooms/<id>/ws', (Request req, String id) {
    return webSocketHandler((channel, _) => rooms.connect(id, channel))(req);
  });

  // Stream: hybrid. If the download is finished the object is on S3 → hand the
  // browser a presigned URL (fast, offloads the server). Until the object lands
  // on S3 (still downloading, or finished but not yet uploaded) → hand back the
  // local-file route, which streams the copy on the local download disk (never
  // the rclone VFS, whose reads would abort the concurrent S3 upload).
  r.get('/stream/<id>', (Request req, String id) async {
    final resolved = await resolveFile(id);
    if (resolved == null) {
      return _json({'error': 'torrent not found or no such file'}, 404);
    }
    final (info, file) = resolved;
    log(req, 'watched', StreamId.parse(id)!.hash, file.name);

    // NB: Transmission's `isFinished` means "done *seeding*", not "done
    // downloading" — the download-complete signal is percentDone >= 1.0.
    // But 100%-downloaded ≠ uploaded-to-S3: rclone only flushes the completed
    // file from its local VFS cache to the bucket on close/writeback (minutes
    // for a multi-GB file, and a seeding handle can delay it). Handing out a
    // presigned URL before the object lands → 404. So only go S3 once the
    // object actually exists; otherwise keep serving the local copy.
    //
    // `ready` is the in-app (HLS) playback gate: on S3, or else enough of the
    // local copy is there to build the HLS session (see [localStart]).
    final finished = info.percentDone >= 1.0;
    if (offload != null && finished && await offload.fileOnS3(file.name)) {
      final url = await offload.signer.presign(file.name); // name == S3 key
      return _json({
        'url': url,
        'mode': 's3',
        'ready': true,
        'percentDone': info.percentDone,
      });
    }

    // Absolute URL so the browser's <video> can hit it directly (works for
    // both same-origin prod and the cross-origin local dev frontend). The id is
    // carried through verbatim so the local route serves the same file.
    final localUrl = req.requestedUri.replace(path: '/api/file/$id').toString();
    final start = await localStartOf(id, info);
    return _json({
      'url': localUrl,
      'mode': 'local',
      'ready': start?.ready ?? false,
      'startProgress': _fraction(start),
      'percentDone': info.percentDone,
    });
  });

  // Download: only once the file is complete (and, with S3, has landed there).
  // Returns a URL whose response carries Content-Disposition: attachment so the
  // browser saves the file instead of streaming it inline: a presigned S3 URL,
  // or the local-file route without S3.
  r.get('/download/<id>', (Request req, String id) async {
    final resolved = await resolveFile(id);
    if (resolved == null) {
      return _json({'error': 'torrent not found or no such file'}, 404);
    }
    final (info, file) = resolved;
    if (info.percentDone < 1.0) return _json({'error': 'not ready yet'}, 409);
    log(req, 'downloaded', StreamId.parse(id)!.hash, file.name);
    if (offload == null) {
      final url = req.requestedUri.replace(
        path: '/api/file/$id',
        queryParameters: {'download': '1'},
      );
      return _json({'url': url.toString()});
    }
    if (!await offload.fileOnS3(file.name)) {
      return _json({'error': 'not ready yet'}, 409);
    }
    final url = await offload.signer.presignDownload(file.name);
    return _json({'url': url});
  });

  // Local file streaming with byte-accurate HTTP Range support. Only serves up
  // to the contiguously-downloaded prefix (Transmission's bytesCompleted), so
  // with sequential download the player can read from the start while the rest
  // is still arriving.
  r.get('/file/<id>', (Request req, String id) async {
    final resolved = await resolveFile(id);
    if (resolved == null) {
      return _json({'error': 'torrent not found or no such file'}, 404);
    }
    final (info, tf) = resolved;
    // A downloading/finished-but-not-yet-uploaded torrent stays on the local
    // download disk; only once its object is on S3 does the offloader relocate
    // it onto DOWNLOAD_DIR (e.g. an rclone mount) — by which point playback
    // uses the presigned S3 URL, not this route.
    final file = localFileOf(
      info,
      tf,
      fallbackDir: downloadDir,
      incompleteDir: incompleteDir,
    );
    if (file == null) {
      return _json({'error': 'file not on disk yet', 'name': tf.name}, 404);
    }

    final total = tf.length;
    // Bytes safe to serve: whole file if download complete, else the
    // contiguous downloaded prefix (percentDone, not the seeding-done flag).
    final available = info.percentDone >= 1.0 ? total : tf.bytesCompleted;
    final contentType = _contentTypeFor(tf.name);

    final range = req.headers['range'];
    Log.d(
      'req',
      'file/$id range=${range ?? '(none)'} '
          'available=$available/$total',
    );
    // Parsed against `available`, not `total`, so a range can never point past
    // what has actually been downloaded. Shares the proxy's parser rather than
    // reimplementing it — the old inline version mishandled suffix ranges,
    // reading `bytes=-500` as 0-500 (the FIRST 501 bytes) instead of the last
    // 500, which is what ffmpeg uses to read an MKV's Cues near EOF.
    var start = 0;
    var end = available - 1;
    if (range != null) {
      final parsed = S3RangeProxy.parseRange(range, available);
      if (parsed == null) {
        return Response(
          416,
          headers: {
            'Content-Range': 'bytes */$total',
            'Accept-Ranges': 'bytes',
          },
        );
      }
      start = parsed.$1;
      end = parsed.$2;
    }

    if (available <= 0 || start > end || start >= available) {
      return Response(
        416,
        headers: {'Content-Range': 'bytes */$total', 'Accept-Ranges': 'bytes'},
      );
    }

    final length = end - start + 1;
    // A range-less GET of a complete file (a browser download) is a plain 200.
    final partial = range != null || length != total;
    return Response(
      partial ? 206 : 200,
      body: _rangeStream(file, start, end),
      headers: {
        'Content-Type': contentType,
        'Accept-Ranges': 'bytes',
        'Content-Length': '$length',
        if (partial) 'Content-Range': 'bytes $start-$end/$total',
        if (req.url.queryParameters['download'] == '1')
          'Content-Disposition': _attachment(tf.name),
        'Cache-Control': 'no-store',
        // So the cross-origin (local dev) <video> can read range metadata.
        'Access-Control-Expose-Headers':
            'Content-Range, Accept-Ranges, Content-Length',
      },
    );
  });

  // ---- Live HLS (multi-audio + subtitles + Dolby→AAC) --------------------
  // The in-app player streams via these routes. Segments are generated on
  // demand from the presigned S3 URL — no pre-transcode, no stored segments.
  // Served from S3 once the file has landed there, else from the local copy as
  // it downloads (see `TorrentMediaResolver`); needs a usable MKV index.
  // Otherwise 409, or 503 while the file is still downloading.
  //
  // `<id>` is a stream id (`<hash>` or `<hash>.<fileIndex>`, see [StreamId]) and
  // is also the HLS session key, so each episode of a season pack gets its own
  // session, ffmpeg producer and proxy cache. It has to be a single path segment
  // rather than a query parameter: the media playlists these serve reference
  // their own init/segments relatively, and hls.js resolves those against the
  // playlist URL — a query string would be dropped on the way.

  // Master playlist: single muxed (video+audio) variant + (text) subtitle groups.
  // `?a=<order>` selects which audio track the variant embeds (default: the
  // source's default track). The frontend reloads the master with a new `a` to
  // switch audio (hls.js loadSource swap).
  r.get('/hls/<id>/master.m3u8', (Request req, String id) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    await segments.videoInit(s); // populate codec string for the master CODECS
    final a = int.tryParse(req.url.queryParameters['a'] ?? '');
    final v = req.url.queryParameters['v'];
    return _m3u8(HlsPlaylists.master(s, audioOrder: a, viewer: v));
  });

  // Audio-track list for the player's language menu. The muxed manifest has no
  // EXT-X-MEDIA:TYPE=AUDIO group, so hls.js can't supply this — the frontend
  // reads it here and switches by reloading the master with `?a=<order>`.
  r.get('/hls/<id>/audio-tracks', (Request req, String id) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    return _json([
      for (final a in s.probe.audio)
        {
          'order': a.order,
          'label': a.label,
          'language': a.language,
          'isDefault': a.isDefault,
          'channels': a.channels,
          'codec': a.codec,
        },
    ]);
  });

  // Muxed media playlist + init + segments, per audio track `<t>` (= audio
  // order). Each segment carries video (copied) + that audio track (AAC),
  // interleaved by one continuous ffmpeg → A/V stays in sync by construction.
  // Under `v/<viewer>/` (see [HlsPlaylists.master]) each viewer gets its own
  // ffmpeg; the bare `m/` routes serve frontends from before that.
  Future<Response> muxedMedia(String id) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    return _m3u8(HlsPlaylists.muxedMedia(s));
  }

  Future<Response> muxedInit(String id, String t, String? viewer) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    final bytes = await segments.muxedInit(s, int.parse(t), viewer: viewer);
    if (bytes == null) {
      return unlessDownloading(id, Response.notFound('no init'));
    }
    return _mp4(bytes);
  }

  Future<Response> muxedSegment(
    String id,
    String t,
    String seg,
    String? viewer,
  ) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    final mux = await segments.muxedSegment(
      s,
      int.parse(t),
      int.parse(seg),
      viewer: viewer,
    );
    if (mux == null) {
      Log.d('req', 'm/$t/$seg.m4s → no segment (timeout/out-of-range)');
      return unlessDownloading(id, Response.notFound('no segment'));
    }
    Log.d('req', 'm/$t/$seg.m4s → 200 ${mux.total}B (streamed)');
    // Streamed from disk, not buffered: the length is known from the parts'
    // on-disk sizes, so Content-Length stays exact. `mux` owns open file
    // handles which its stream closes — including on client disconnect.
    return Response.ok(
      mux.stream(),
      headers: {
        'Content-Type': 'video/mp4',
        'Content-Length': '${mux.total}',
        'Cache-Control': 'public, max-age=3600',
      },
    );
  }

  const v = 'v/<v|${HlsPlaylists.viewerPattern}>';
  r.get(
    '/hls/<id>/m/<t|[0-9]+>/index.m3u8',
    (Request req, String id, String t) => muxedMedia(id),
  );
  r.get(
    '/hls/<id>/$v/m/<t|[0-9]+>/index.m3u8',
    (Request req, String id, String v, String t) => muxedMedia(id),
  );
  r.get(
    '/hls/<id>/m/<t|[0-9]+>/init.mp4',
    (Request req, String id, String t) => muxedInit(id, t, null),
  );
  r.get(
    '/hls/<id>/$v/m/<t|[0-9]+>/init.mp4',
    (Request req, String id, String v, String t) => muxedInit(id, t, v),
  );
  r.get(
    '/hls/<id>/m/<t|[0-9]+>/<seg|[0-9]+>.m4s',
    (Request req, String id, String t, String seg) =>
        muxedSegment(id, t, seg, null),
  );
  r.get(
    '/hls/<id>/$v/m/<t|[0-9]+>/<seg|[0-9]+>.m4s',
    (Request req, String id, String v, String t, String seg) =>
        muxedSegment(id, t, seg, v),
  );

  // Subtitle media playlist + per-segment WebVTT (windowed ffmpeg seek, cached).
  r.get('/hls/<id>/s/<t|[0-9]+>/index.m3u8', (
    Request req,
    String id,
    String t,
  ) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    return _m3u8(HlsPlaylists.subtitleMedia(s));
  });
  r.get('/hls/<id>/s/<t|[0-9]+>/<seg|[0-9]+>.vtt', (
    Request req,
    String id,
    String t,
    String seg,
  ) async {
    final s = await hls.get(id);
    if (s == null) return notReadyForHls(id);
    final vtt = await segments.vttSegment(s, int.parse(t), int.parse(seg));
    if (vtt == null) {
      return unlessDownloading(id, Response.notFound('no subtitle'));
    }
    return Response.ok(
      vtt,
      headers: {
        'Content-Type': 'text/vtt; charset=utf-8',
        'Cache-Control': 'public, max-age=3600',
      },
    );
  });

  return (
    router: r,
    dispose: () {
      offload?.dispose();
      suggestions?.dispose();
    },
  );
}

/// `attachment` with the file's base name, ASCII-safe plus RFC 5987 for the
/// rest (release names are often accented).
String _attachment(String path) {
  final name = path.split('/').last;
  final ascii = name.replaceAll(RegExp(r'[^\x20-\x7E]|["\\]'), '_');
  return 'attachment; filename="$ascii"; '
      "filename*=UTF-8''${Uri.encodeComponent(name)}";
}

Response _m3u8(String body) => Response.ok(
  body,
  headers: {
    'Content-Type': 'application/vnd.apple.mpegurl',
    'Cache-Control': 'no-cache',
  },
);

Response _mp4(List<int> bytes) => Response.ok(
  bytes,
  headers: {
    'Content-Type': 'video/mp4',
    'Cache-Control': 'public, max-age=3600',
  },
);

/// Streams `[start, end]` (inclusive) of [file] in chunks, **always closing the
/// underlying handle** — the `finally` runs whether the stream completes or the
/// subscription is cancelled (client disconnect). `File.openRead` could leak the
/// fd on an aborted Range request; a leaked handle on the rclone mount keeps the
/// file "in use" so rclone never flushes it to S3 (the object then 404s).
Stream<List<int>> _rangeStream(File file, int start, int end) async* {
  final raf = await file.open();
  try {
    await raf.setPosition(start);
    var pos = start;
    const chunkSize = 256 * 1024;
    while (pos <= end) {
      final n = (end - pos + 1) < chunkSize ? (end - pos + 1) : chunkSize;
      final bytes = await raf.read(n);
      if (bytes.isEmpty) break;
      yield bytes;
      pos += bytes.length;
    }
  } finally {
    await raf.close();
  }
}

Response _json(Object data, [int status = 200, String? cache]) => Response(
  status,
  body: jsonEncode(data),
  headers: {'Content-Type': 'application/json', 'Cache-Control': ?cache},
);

/// [p] as 0..1 for the player's "preparing playback" bar; null once there is
/// nothing left to wait for, or nothing is known yet (no local file).
double? _fraction(StartProgress? p) =>
    p == null || p.ready || p.needed == 0 ? null : p.have / p.needed;
