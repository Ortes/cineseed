import 'package:dio/dio.dart';
import 'package:flutter/services.dart';

/// A playback failure in words the viewer can act on, plus the raw [detail].
class PlaybackError {
  const PlaybackError(this.title, this.hint, this.detail);

  final String title;
  final String hint;
  final String detail;

  static const _vlc = 'Download it and open it in VLC instead.';

  /// [refusal] is the backend's reason for refusing the HLS stream
  /// (`HlsRefusal` codes), fetched when the master playlist didn't load.
  factory PlaybackError.from(Object e, {String? refusal}) {
    final detail = '$e';
    switch (refusal) {
      case 'not_matroska':
        return PlaybackError(
          'This file format isn\'t supported by the in-app player',
          'The player only streams MKV files. $_vlc',
          detail,
        );
      case 'no_index':
        return PlaybackError(
          'This MKV has no seek index',
          'The player needs the file\'s Cues index to cut it into segments. '
              '$_vlc',
          detail,
        );
      case 'no_video':
        return PlaybackError(
          'This file has no video',
          'The server found no video stream in it.',
          detail,
        );
      case 'unreadable':
        return PlaybackError(
          'The server couldn\'t read this file',
          'It may be damaged or incomplete.',
          detail,
        );
      case 'no_source':
        return PlaybackError(
          'This file is no longer available',
          'It was removed, or isn\'t on the server any more.',
          detail,
        );
    }
    if (e is DioException) {
      final status = e.response?.statusCode;
      return status == null
          ? PlaybackError(
              'Can\'t reach the server',
              'Check your connection, then reload.',
              detail,
            )
          : PlaybackError(
              'The server answered with an error ($status)',
              'Reload to try again.',
              detail,
            );
    }
    if (e is PlatformException) return _classify(e.code, e.message ?? '');
    return PlaybackError('Could not play this file', '', detail);
  }

  /// From a failure during playback: video_player only keeps the message.
  factory PlaybackError.fromMessage(String message) => _classify(null, message);

  /// hls.js failures arrive as `MEDIA_ERR_NETWORK` with `<type> / <details>`.
  static PlaybackError _classify(String? code, String message) {
    final detail = code == null ? message : '$code: $message';
    final parts = message.split(' / ');
    final type = parts.first;
    final details = parts.length > 1 ? parts[1] : '';
    if (type == 'networkError') {
      if (details.startsWith('manifest') || details.startsWith('level')) {
        return PlaybackError(
          'The server refused to stream this file',
          'Reload to try again.',
          detail,
        );
      }
      return PlaybackError(
        'The video stopped loading',
        'Part of the stream couldn\'t be fetched from the server. '
            'Reload to try again.',
        detail,
      );
    }
    if (type == 'mediaError' || type == 'muxError') {
      return PlaybackError(
        'Your browser couldn\'t play this stream',
        'It rejected the video or audio data. Another browser may play it.',
        detail,
      );
    }
    switch (code) {
      case 'MEDIA_ERR_DECODE':
        return PlaybackError(
          'Your browser can\'t decode this video',
          'Another browser may play it, or download it and open it in VLC.',
          detail,
        );
      case 'MEDIA_ERR_SRC_NOT_SUPPORTED':
        return PlaybackError(
          'Your browser doesn\'t support this video format',
          'Another browser may play it, or download it and open it in VLC.',
          detail,
        );
      case 'NotAllowedError':
        return PlaybackError(
          'The browser blocked playback',
          'Press play to start.',
          detail,
        );
    }
    return PlaybackError('Could not play this file', '', detail);
  }
}
