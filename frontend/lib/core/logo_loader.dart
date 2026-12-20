import 'dart:math' as math;

import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:material_ui/material_ui.dart';

import 'theme.dart';

/// The app's loading indicator: the logo, animated. The reel turns, feeding
/// its film out to the right, and the sprout sways. Same drawing as the loader
/// in `web/index.html`, which shows before Flutter starts.
class LogoLoader extends HookWidget {
  const LogoLoader({super.key, this.size = 64});

  /// Height; the width follows the logo's aspect ratio.
  final double size;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final intro = useAnimationController(duration: _introDuration);
    final loop = useAnimationController(duration: _loopDuration);
    useEffect(() {
      if (still) {
        intro.value = 1;
      } else {
        intro.forward();
        loop.repeat();
      }
      return null;
    }, [still]);

    return Semantics(
      label: 'Loading',
      child: CustomPaint(
        size: Size(size * _box.width / _box.height, size),
        painter: _LogoPainter(intro, loop),
      ),
    );
  }
}

const _introDuration = Duration(milliseconds: 1100);

/// Long enough for whole cycles of everything below: 8 reel turns (3 s each),
/// 4 sways of the left leaf, 5 of the right.
const _loopDuration = Duration(seconds: 24);

/// The logo's coordinates (the icon's, reel centre at 0,0).
const _box = Rect.fromLTWH(-190, -300, 380, 490);

class _LogoPainter extends CustomPainter {
  _LogoPainter(this.intro, this.loop)
    : super(repaint: Listenable.merge([intro, loop]));

  final Animation<double> intro;
  final Animation<double> loop;

  /// Eight tapered spokes, from the hub to the outer ring.
  static final _spokes = () {
    const corners = [
      Offset(55, -8),
      Offset(157, -13),
      Offset(157, 13),
      Offset(55, 8),
    ];
    final all = Path();
    for (var i = 0; i < 8; i++) {
      final a = (22.5 + 45 * i) * math.pi / 180;
      all.addPolygon([
        for (final p in corners)
          Offset(
            p.dx * math.cos(a) - p.dy * math.sin(a),
            p.dx * math.sin(a) + p.dy * math.cos(a),
          ),
      ], true);
    }
    return all;
  }();

  static final _hub = () {
    final hub = Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: Offset.zero, radius: 62))
      ..addOval(Rect.fromCircle(center: Offset.zero, radius: 14));
    for (var i = 0; i < 6; i++) {
      final a = i * math.pi / 3;
      hub.addOval(
        Rect.fromCircle(
          center: Offset(42 * math.cos(a), 42 * math.sin(a)),
          radius: 9.5,
        ),
      );
    }
    return hub;
  }();

  /// A leaf along +x from its base at 0,0, its midrib cut out.
  static final _leaf = Path.combine(
    PathOperation.difference,
    Path()
      ..cubicTo(16, -68, 96, -86, 132, 0)
      ..cubicTo(96, 32, 34, 34, 0, 0)
      ..close(),
    Path()
      ..moveTo(4, -3)
      ..quadraticBezierTo(58, -15, 108, -39)
      ..lineTo(108, -33)
      ..quadraticBezierTo(58, -9, 4, 3)
      ..close(),
  );

  static final _stems = [
    Path()
      ..moveTo(-4, -166)
      ..cubicTo(-4, -178, -7, -184, -12, -189),
    Path()
      ..moveTo(4, -166)
      ..cubicTo(4, -180, 8, -187, 12, -192),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    double phase(double begin, double end, Curve curve) =>
        curve.transform(Interval(begin, end).transform(intro.value));
    final cycles = loop.value * _loopDuration.inSeconds;
    double sway(double period) =>
        3 * math.pi / 180 * math.sin(2 * math.pi * cycles / period);

    final fill = Paint()..color = CineseedColors.cream;
    final line = Paint()
      ..color = CineseedColors.cream
      ..style = PaintingStyle.stroke;

    canvas
      ..scale(size.height / _box.height)
      ..translate(-_box.left, -_box.top);

    // Film tail, unrolling to the right.
    canvas.drawRect(
      Rect.fromLTWH(0, 163, 178 * phase(.2, .65, Curves.easeOut), 12),
      fill,
    );

    // Reel: pops in, turns counter-clockwise so its bottom feeds the film.
    final pop = phase(0, .55, Curves.easeOutBack);
    final opacity = phase(0, .4, Curves.linear);
    final reelFill = Paint()
      ..color = CineseedColors.cream.withValues(alpha: opacity);
    final reelLine = Paint()
      ..color = reelFill.color
      ..style = PaintingStyle.stroke;
    canvas
      ..save()
      ..scale(.6 + .4 * pop)
      ..rotate(-2 * math.pi * cycles / 3)
      ..drawCircle(Offset.zero, 165, reelLine..strokeWidth = 20)
      ..drawCircle(Offset.zero, 138, reelLine..strokeWidth = 6)
      ..drawPath(_spokes, reelFill)
      ..drawPath(_hub, reelFill)
      ..restore();

    // Stems, drawn up out of the reel.
    final drawn = phase(.3, .5, Curves.easeOut);
    line
      ..strokeWidth = 8
      ..strokeCap = StrokeCap.round;
    for (final stem in _stems) {
      for (final metric in stem.computeMetrics()) {
        canvas.drawPath(metric.extractPath(0, metric.length * drawn), line);
      }
    }

    // Leaves: grow from their base, then sway.
    void leaf(
      Offset base,
      double angle,
      double scale,
      double grow,
      double sway,
    ) {
      if (grow <= 0) return;
      canvas
        ..save()
        ..translate(base.dx, base.dy)
        ..rotate(angle * math.pi / 180 + sway)
        ..scale(scale * grow)
        ..drawPath(_leaf, fill)
        ..restore();
    }

    leaf(
      const Offset(-12, -189),
      -146,
      1,
      phase(.45, .95, Curves.easeOutBack),
      sway(6),
    );
    leaf(
      const Offset(12, -192),
      -39,
      1.08,
      phase(.55, 1, Curves.easeOutBack),
      -sway(4.8),
    );
  }

  @override
  bool shouldRepaint(_LogoPainter old) =>
      old.intro != intro || old.loop != loop;
}
