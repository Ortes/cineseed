import 'dart:io';

import 'package:hls_remux/hls_remux.dart';
import 'package:test/test.dart';

/// Fake ffmpeg (as in segment_producer_test): writes init.mp4 and 6 segments
/// from `-start_number`, then waits for `q` — or exits at once with `eof`.
String _mock(bool eof) =>
    '''#!/usr/bin/env bash
dir=""; start=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -hls_segment_filename) dir="\$(dirname "\$2")"; shift 2;;
    -start_number) start="\$2"; shift 2;;
    *) shift;;
  esac
done
mkdir -p "\$dir"
: > "\$dir/init.mp4"
i=\$start
while [ \$i -lt \$((start+6)) ]; do
  printf 'seg%d' "\$i" > "\$dir/\$i.m4s.tmp" && mv "\$dir/\$i.m4s.tmp" "\$dir/\$i.m4s"
  i=\$((i+1))
  sleep 0.02
done
${eof ? 'exit 0' : 'while read -r line; do [ "\$line" = "q" ] && break; done'}
''';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pm_test_');
    for (final eof in [false, true]) {
      final f = File('${tmp.path}/ffmpeg_$eof.sh');
      await f.writeAsString(_mock(eof));
      await Process.run('chmod', ['+x', f.path]);
    }
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  ProducerManager manager({
    int max = 3,
    bool eof = false,
    Duration idle = const Duration(seconds: 60),
  }) => ProducerManager(
    config: ProducerConfig(
      ffmpegBin: '${tmp.path}/ffmpeg_$eof.sh',
      tempRoot: '${tmp.path}/producers',
      targetSeconds: 6,
      pollInterval: const Duration(milliseconds: 30),
      segmentTimeout: const Duration(seconds: 3),
      idleKillDelay: idle,
    ),
    maxProducers: max,
  );

  final boundaries = [for (var i = 0; i <= 30; i++) (i * 6).toDouble()];

  Future<bool> get(ProducerManager pm, String key, int i) async {
    final ref = await pm.getSegment(
      key: key,
      url: 'http://127.0.0.1/none',
      boundaries: boundaries,
      timescale: 16000,
      outputArgs: const [],
      i: i,
    );
    await ref?.dispose();
    return ref != null;
  }

  int producers() {
    final d = Directory('${tmp.path}/producers');
    return d.existsSync() ? d.listSync().whereType<Directory>().length : 0;
  }

  test('two viewers far apart in one film both get their segments', () async {
    final pm = manager();
    addTearDown(pm.killAll);
    for (var n = 0; n < 3; n++) {
      final got = await Future.wait([
        get(pm, 'm:h:0:alice', n),
        get(pm, 'm:h:0:bob', 20 + n),
      ]);
      expect(got, [true, true]);
    }
    expect(producers(), 2);
  });

  test('an audio switch kills only that viewer\'s old track', () async {
    final pm = manager();
    addTearDown(pm.killAll);
    await get(pm, 'm:h:0:alice', 0);
    await get(pm, 'm:h:0:bob', 0);
    await get(pm, 'm:h:1:alice', 0);
    expect(producers(), 2);
    expect(await get(pm, 'm:h:0:bob', 1), isTrue); // bob's kept running
  });

  test('past the cap, the least recently used producer goes', () async {
    final pm = manager(max: 2);
    addTearDown(pm.killAll);
    await get(pm, 'm:h:0:a', 0);
    await get(pm, 'm:h:0:b', 0);
    await get(pm, 'm:h:0:a', 1); // a used last → b is the LRU
    await get(pm, 'm:h:0:c', 0);
    expect(producers(), 2);
  });

  test('a producer nobody asks a segment from is reaped', () async {
    final pm = manager(idle: const Duration(milliseconds: 200));
    addTearDown(pm.killAll);
    // The mock's init.mp4 is empty: this waits out segmentTimeout (3 s, past
    // the idle delay) and returns null. The wait holds the producer.
    await pm.getInit(
      key: 'm:h:0:a',
      url: 'http://127.0.0.1/none',
      boundaries: boundaries,
      timescale: 16000,
      outputArgs: const [],
    );
    expect(producers(), 1);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(producers(), 0);
  });

  test('a producer that ran to the end frees its temp dir', () async {
    final pm = manager(eof: true, idle: const Duration(milliseconds: 200));
    addTearDown(pm.killAll);
    expect(await get(pm, 'm:h:0:a', 25), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(producers(), 0);
  });
}
