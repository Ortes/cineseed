import 'package:cineseed/core/logo_loader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('animates, sized by height', (tester) async {
    await tester.pumpWidget(_app(const LogoLoader(size: 49)));
    expect(tester.getSize(find.byType(LogoLoader)), const Size(38, 49));
    // Through the intro and into the loop, painting every frame.
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.hasRunningAnimations, isTrue);
  });

  testWidgets('holds still when animations are off', (tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: _app(const LogoLoader()),
      ),
    );
    expect(tester.hasRunningAnimations, isFalse);
  });
}

/// What the app provides around every screen.
Widget _app(Widget child) => Directionality(
  textDirection: TextDirection.ltr,
  child: Center(child: child),
);
