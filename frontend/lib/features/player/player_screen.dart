import 'dart:async';
import 'dart:js_interop';

import 'package:cineseed_shared/cineseed_shared.dart';
import 'package:chewie/chewie.dart' hide CastButton;
import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_web_hls/video_player_web_hls.dart';
import 'package:web/web.dart' as web;

import '../../core/api_client.dart';
import '../../core/debug_log.dart';
import '../../core/logo_loader.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import '../../core/visitor.dart';
import '../room/room_provider.dart';
import '../room/room_sync.dart';
import '../room/room_widgets.dart';
import '../search/format_helpers.dart';
import 'cast_button.dart';
import 'playback_error.dart';
import 'watched_button.dart';

class PlayerScreen extends HookConsumerWidget {
  final String hash;

  /// Which video file inside the torrent to play — its index in the torrent's
  /// own file list. Null means the torrent's primary (largest) video, which is
  /// all a single-video torrent has.
  final int? fileIndex;

  /// Shown in the AppBar instead of the torrent name — the episode's filename,
  /// when the user picked it from a multi-file torrent.
  final String? title;

  /// Watch-together room from an invite link (`?room=<id>`): the player asks
  /// for a name and joins before anything plays. Null when opened normally;
  /// the host joins the room it creates from the AppBar without a reload.
  final String? room;

  const PlayerScreen({
    super.key,
    required this.hash,
    this.fileIndex,
    this.title,
    this.room,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final video = useState<VideoPlayerController?>(null);
    final chewie = useState<ChewieController?>(null);
    final error = useState<PlaybackError?>(null);
    final downloading = useState(false);
    final startProgress = useState<double?>(null);
    // Whether we're presenting fullscreen. Mirrors the Chewie controller's
    // flag, but as Flutter state so the layout (full-bleed, no AppBar) rebuilds.
    final fullscreen = useState(false);
    // Stable key so the player element — and its underlying <video> platform
    // view — is preserved across rebuilds (e.g. when the AppBar appears /
    // disappears on fullscreen toggle), instead of being torn down + reloaded.
    final playerKey = useMemoized(() => GlobalKey(), const []);

    // Browsers reject play() until a user gesture has occurred in the document.
    // The latch is set when the user taps a library card to open the player, so
    // a true value means a gesture happened and autoplay is allowed. On a direct
    // page load / reload straight onto /watch/:hash the latch is false (it lives
    // only in memory) — autoplay would be rejected, so start paused and let the
    // user press play.
    final autoPlay = ref.read(userInitiatedPlaybackProvider);

    final streamId = ApiClient.streamId(hash, fileIndex);
    final roomClient = ref.watch(roomProvider);
    // An invite link: nothing plays until the guest has joined — their tap on
    // Join is also the gesture that lets the player call play() later.
    final needsJoin = room != null && roomClient?.roomId != room;
    // Leaving the player leaves the room; the notifier outlives this widget.
    final roomNotifier = ref.read(roomProvider.notifier);
    useEffect(() => roomNotifier.leave, [roomNotifier]);
    useRoomSync(
      vc: video.value,
      room: roomClient,
      claimState: roomClient?.creator ?? false,
    );

    useEffect(() {
      if (needsJoin) return null;
      var cancelled = false;
      // Cancels the in-flight backend calls when the player reloads (hash change
      // / navigation away), instead of merely discarding their results.
      final cancelToken = CancelToken();
      VideoPlayerController? vc;
      ChewieController? cc;
      StreamSubscription<void>? tracksSub;
      StreamSubscription<String?>? cuesSub;

      DebugLog.log(
        'PLAYER',
        'open hash=$hash file=$fileIndex autoPlay=$autoPlay',
      );

      Future(() async {
        try {
          // In-app playback goes through live HLS, which can start once the
          // backend says `ready`: on S3, or while downloading as soon as the
          // file's header and Cues are in (usually seconds). Poll until then.
          final api = ref.read(apiClientProvider);
          while (true) {
            final status = await api.streamStatus(
              hash,
              fileIndex: fileIndex,
              cancelToken: cancelToken,
            );
            DebugLog.log(
              'PLAYER',
              'streamStatus mode=${status.mode} ready=${status.ready} '
                  'url=${status.url}',
            );
            if (cancelled) return;
            downloading.value = !status.ready;
            startProgress.value = status.startProgress;
            if (status.ready) break;
            await Future<void>.delayed(const Duration(seconds: 2));
            if (cancelled) return;
          }
          // One backend ffmpeg per viewer: this browser, or the whole room.
          final viewer = ref.read(roomProvider)?.roomId ?? Visitor.id;
          final url = api.hlsMasterUrl(
            hash,
            fileIndex: fileIndex,
            viewer: viewer,
          );
          DebugLog.log('PLAYER', 'init HLS master $url');
          vc = VideoPlayerController.networkUrl(Uri.parse(url));
          await vc!.initialize();
          DebugLog.log(
            'PLAYER',
            'initialized size=${vc!.value.size} '
                'duration=${vc!.value.duration}',
          );
          // In a room the sync hook seeks to the room's position and starts
          // playback; this browser's own resume point does not apply.
          final inRoom = ref.read(roomProvider) != null;
          final resumeAt = inRoom
              ? null
              : PlaybackPosition.load(ApiClient.streamId(hash, fileIndex));
          DebugLog.log('PLAYER', 'resume at $resumeAt (room: $inRoom)');
          cc = ChewieController(
            videoPlayerController: vc!,
            autoPlay: autoPlay && !inRoom,
            startAt: resumeAt,
            looping: false,
            // Web: don't let Chewie push its own fullscreen route. That route
            // reparents the <video> platform view and, on exit, forces a full
            // hls.js reload + rebuffer. Instead the player stays mounted in
            // place and we drive the browser Fullscreen API + layout ourselves.
            disableFullScreenRoute: true,
            // Subtitles 1.6× Chewie's default (18 → 28.8). Only the size is
            // overridden — colour stays inherited from the surrounding
            // DefaultTextStyle, and the box/alignment/markup defaults are kept.
            subtitleStyle: const SubtitleStyle(
              textStyle: TextStyle(fontSize: 28.8),
            ),
            bufferingBuilder: (_) => const Center(child: LogoLoader()),
            errorBuilder: (context, errorMessage) =>
                _ErrorView(PlaybackError.fromMessage(errorMessage)),
            onSubtitleTrackChanged: (track) {
              // playerId is the federated texture id the HLS plugin keys on —
              // the VideoPlayer widget relies on it too, despite its
              // visibleForTesting annotation.
              // ignore: invalid_use_of_visible_for_testing_member
              final id = vc!.playerId;
              // SubtitleTrack.id is the hls.js track index; -1 = off.
              final order = track == null ? -1 : track.id as int;
              DebugLog.log(
                'ACTION',
                'subtitle track → $order '
                    '(${track?.label ?? 'off'})',
              );
              VideoPlayerPluginHls.instance?.setSubtitleTrack(id, order);
            },
            onAudioTrackChanged: (track) {
              // Muxed HLS: each audio track is a distinct variant, so switch by
              // reloading the master with `?a=<order>` in place (hls.js
              // loadSource), restoring the current position. Rebuffers briefly.
              // selectAudioTrack already owns activeAudioTrackId; the id is the
              // backend order.
              final order = track.id as int;
              // ignore: invalid_use_of_visible_for_testing_member
              final id = vc!.playerId;
              final pos = vc!.value.position.inMilliseconds / 1000.0;
              final newUrl = api.hlsMasterUrl(
                hash,
                fileIndex: fileIndex,
                audioOrder: order,
                viewer: viewer,
              );
              DebugLog.log(
                'ACTION',
                'audio track → $order (${track.label}) '
                    'reload @${pos.toStringAsFixed(1)}s $newUrl',
              );
              VideoPlayerPluginHls.instance?.switchHlsSource(id, newUrl, pos);
            },
          );
          // Wire HLS subtitle track discovery + live cue delivery.
          final hls = VideoPlayerPluginHls.instance;
          if (hls != null) {
            // ignore: invalid_use_of_visible_for_testing_member
            final id = vc!.playerId;
            void applyTracks() {
              cc!.setSubtitleTracks([
                for (final t in hls.getSubtitleTracks(id))
                  SubtitleTrack(
                    id: t.id,
                    label: t.label ?? t.language ?? 'Track ${t.id + 1}',
                    language: t.language,
                  ),
              ]);
            }

            applyTracks();
            tracksSub = hls
                .subtitleTracksChanged(id)
                .listen((_) => applyTracks());
            cuesSub = hls
                .subtitleCues(id)
                .listen((text) => cc!.setLiveSubtitle(text));
          }

          // Audio tracks come from the backend (the muxed manifest has no
          // hls.js audio renditions). Switching reloads the master in place.
          final tracks = await api.audioTracks(
            hash,
            fileIndex: fileIndex,
            cancelToken: cancelToken,
          );
          DebugLog.log('PLAYER', 'audioTracks ${tracks.length}');
          if (tracks.isNotEmpty) {
            final def = tracks.firstWhere(
              (t) => t.isDefault,
              orElse: () => tracks.first,
            );
            cc!.activeAudioTrackId = def.order;
            cc!.setAudioTracks([
              for (final t in tracks)
                AudioTrack(id: t.order, label: t.label, language: t.language),
            ]);
          }
          if (cancelled) {
            tracksSub?.cancel();
            cuesSub?.cancel();
            vc!.dispose();
            cc!.dispose();
            return;
          }
          video.value = vc;
          chewie.value = cc;
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) {
            DebugLog.log('PLAYER', 'setup cancelled (player reload)');
            return; // expected on reload — not a playback error
          }
          if (!cancelled) error.value = PlaybackError.from(e);
          DebugLog.log('PLAYER', 'setup error: $e');
        } catch (e) {
          DebugLog.log('PLAYER', 'setup error: $e');
          // hls.js keeps the playlist's response body to itself: ask the
          // backend why it refused the file.
          String? refusal;
          if (e is PlatformException && '${e.message}'.contains('manifest')) {
            refusal = await ref
                .read(apiClientProvider)
                .hlsRefusal(hash, fileIndex: fileIndex)
                .catchError((Object _) => null);
            DebugLog.log('PLAYER', 'HLS refusal: $refusal');
          }
          if (!cancelled) error.value = PlaybackError.from(e, refusal: refusal);
        }
      });

      return () {
        DebugLog.log(
          'PLAYER',
          'dispose hash=$hash file=$fileIndex — cancel requests + teardown',
        );
        cancelled = true;
        cancelToken.cancel('player reload');
        tracksSub?.cancel();
        cuesSub?.cancel();
        cc?.dispose();
        vc?.dispose();
      };
      // Re-runs on a file change too: switching episodes within one season pack
      // reuses this widget, and only the file index differs.
    }, [hash, fileIndex, needsJoin]);

    // Debug only: log user actions (play/pause + seeks) off the controller's
    // value stream. A position jump > ~1 s between ticks is treated as a seek
    // (normal playback advances by far less per tick). No-op when debug is off.
    useEffect(() {
      final vc = video.value;
      if (vc == null || !DebugLog.enabled) return null;
      var lastPlaying = vc.value.isPlaying;
      var lastPos = vc.value.position;
      void listener() {
        final v = vc.value;
        if (v.isPlaying != lastPlaying) {
          lastPlaying = v.isPlaying;
          DebugLog.log(
            'ACTION',
            '${v.isPlaying ? 'play' : 'pause'} @${v.position.inMilliseconds / 1000.0}s',
          );
        }
        final jump = (v.position - lastPos).inMilliseconds;
        if (jump.abs() > 1000) {
          DebugLog.log(
            'ACTION',
            'seek ${lastPos.inMilliseconds / 1000.0}s → '
                '${v.position.inMilliseconds / 1000.0}s',
          );
        }
        lastPos = v.position;
      }

      vc.addListener(listener);
      return () => vc.removeListener(listener);
    }, [video.value]);

    // Marks the video watched once playback reaches 90 % — the credits, give
    // or take. Once only: unmarking it by hand afterwards sticks.
    useEffect(() {
      final vc = video.value;
      if (vc == null) return null;
      void listener() {
        final v = vc.value;
        final total = v.duration.inMilliseconds;
        if (total <= 0 || v.position.inMilliseconds < total * 0.9) return;
        vc.removeListener(listener);
        ref
            .read(watchedProvider.notifier)
            .set(ApiClient.streamId(hash, fileIndex), watched: true);
      }

      vc.addListener(listener);
      return () => vc.removeListener(listener);
    }, [video.value]);

    // Remembers where playback is, so reopening the video resumes there. Saved
    // whenever it moves 5 s from the last save (playback or a seek); forgotten
    // past 90 % — a finished video starts over.
    useEffect(() {
      final vc = video.value;
      if (vc == null) return null;
      final id = ApiClient.streamId(hash, fileIndex);
      var saved = vc.value.position;
      void listener() {
        final v = vc.value;
        final total = v.duration.inMilliseconds;
        if (total > 0 && v.position.inMilliseconds >= total * 0.9) {
          PlaybackPosition.clear(id);
          saved = v.position;
        } else if ((v.position - saved).abs() >= const Duration(seconds: 5)) {
          PlaybackPosition.save(id, v.position);
          saved = v.position;
        }
      }

      vc.addListener(listener);
      return () => vc.removeListener(listener);
    }, [video.value]);

    // Sync Chewie's fullscreen state with the browser's native Fullscreen API.
    // Without this, the fullscreen button only expands the Flutter window area;
    // it doesn't trigger the OS-level browser fullscreen. We also listen for the
    // browser's fullscreenchange event so pressing Escape collapses Chewie too.
    useEffect(() {
      final cc = chewie.value;
      if (cc == null) return null;

      var lastFullScreen = cc.isFullScreen;

      void chewieListener() {
        final isFs = cc.isFullScreen;
        if (isFs == lastFullScreen) return;
        lastFullScreen = isFs;
        fullscreen.value = isFs;
        if (isFs) {
          web.document.documentElement?.requestFullscreen();
        } else {
          if (web.document.fullscreenElement != null) {
            web.document.exitFullscreen();
          }
        }
      }

      final jsHandler = ((JSAny? _) {
        if (web.document.fullscreenElement == null && cc.isFullScreen) {
          cc.exitFullScreen();
        }
      }).toJS;

      cc.addListener(chewieListener);
      web.document.addEventListener('fullscreenchange', jsHandler);

      return () {
        cc.removeListener(chewieListener);
        web.document.removeEventListener('fullscreenchange', jsHandler);
      };
    }, [chewie.value]);

    final library = ref.watch(libraryProvider);
    final torrent = library.asData?.value.firstWhere(
      (t) => t.hashString.toLowerCase() == hash.toLowerCase(),
      orElse: () => const TorrentState(hashString: '', name: ''),
    );
    // The episode's own name when one was picked; otherwise the torrent's.
    final heading = title ?? torrent?.name ?? '';

    Widget body() {
      if (needsJoin) {
        return Padding(
          padding: const EdgeInsets.all(24),
          child: RoomJoinCard(
            title: 'You were invited to watch this together.',
            onJoin: (name) {
              ref.read(userInitiatedPlaybackProvider.notifier).mark();
              roomNotifier.join(id: room!, stream: streamId, name: name);
            },
          ),
        );
      }
      if (downloading.value) {
        final p = startProgress.value;
        return Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  p == null
                      ? 'Preparing playback…'
                      : 'Preparing playback  ·  ${(p * 100).round()} %',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(value: p, minHeight: 4),
                ),
                const SizedBox(height: 10),
                Text(
                  torrent == null || torrent.hashString.isEmpty
                      ? ''
                      : '${fmtBytes(torrent.rateDownload)}/s  ·  '
                            '${torrent.peersConnected} '
                            '${torrent.peersConnected == 1 ? 'peer' : 'peers'}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 12,
                    color: CineseedColors.creamMuted,
                  ),
                ),
              ],
            ),
          ),
        );
      }
      if (error.value != null) return _ErrorView(error.value!);
      if (chewie.value == null) return const LogoLoader();
      final ratio = video.value!.value.aspectRatio;
      final screen = MediaQuery.sizeOf(context);
      final player = AspectRatio(
        // Fullscreen: fill the screen. Chewie letterboxes the picture itself
        // and lays its controls over its whole area, so they snap to the
        // bottom of the screen instead of sitting on the picture.
        aspectRatio: fullscreen.value
            ? screen.width / screen.height
            : (ratio == 0 ? 16 / 9 : ratio),
        // The GlobalKey keeps this Chewie (and its <video> platform view)
        // alive across the AppBar show/hide on fullscreen toggle.
        child: Chewie(key: playerKey, controller: chewie.value!),
      );
      if (roomClient == null) return player;
      return Stack(
        alignment: Alignment.center,
        children: [
          player,
          RoomWaitingBanner(room: roomClient),
        ],
      );
    }

    return Scaffold(
      // Hide the chrome in fullscreen so the video fills the viewport. The
      // player widget itself is preserved via [playerKey], so this is a pure
      // layout change — no teardown, no reload.
      appBar: fullscreen.value
          ? null
          : AppBar(
              title: SelectableText(
                heading.isEmpty ? 'Watch' : heading,
                maxLines: 1,
              ),
              actions: [
                if (roomClient != null)
                  RoomChip(room: roomClient)
                else if (chewie.value != null)
                  WatchTogetherButton(stream: streamId),
                WatchedButton(id: streamId),
                if (chewie.value != null)
                  CastButton(
                    hash: hash,
                    fileIndex: fileIndex,
                    title: heading.isEmpty ? 'Watch' : heading,
                  ),
              ],
            ),
      backgroundColor: Colors.black,
      body: Center(child: body()),
    );
  }
}

/// A [PlaybackError]: what happened, what to do, then the raw detail.
class _ErrorView extends StatelessWidget {
  const _ErrorView(this.error);

  final PlaybackError error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                error.title,
                textAlign: TextAlign.center,
                style: theme.titleMedium?.copyWith(color: CineseedColors.cream),
              ),
              if (error.hint.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  error.hint,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: CineseedColors.cream),
                ),
              ],
              const SizedBox(height: 16),
              SelectableText(
                error.detail,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12,
                  color: CineseedColors.creamMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
