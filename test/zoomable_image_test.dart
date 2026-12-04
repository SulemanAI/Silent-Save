import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:silentsave/widgets/zoomable_image.dart';

void main() {
  Widget buildHarness({
    required TransformationController controller,
    ValueChanged<bool>? onInteractionLockChanged,
    VoidCallback? onSingleTap,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 400,
          height: 600,
          child: ZoomableImage(
            controller: controller,
            minScale: 1.0,
            maxScale: 5.0,
            doubleTapScale: 2.5,
            onInteractionLockChanged: onInteractionLockChanged,
            onSingleTap: onSingleTap,
            child: const SizedBox(
              width: 300,
              height: 300,
              child: ColoredBox(color: Colors.blue),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> performDoubleTap(WidgetTester tester, Offset position) async {
    await tester.tapAt(position);
    await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 20));
    await tester.tapAt(position);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'double tap zooms in to 2.5x anchored on tap and double tap again resets to 1x',
    (tester) async {
      final controller = TransformationController();
      addTearDown(controller.dispose);
      final lockChanges = <bool>[];

      await tester.pumpWidget(
        buildHarness(
          controller: controller,
          onInteractionLockChanged: lockChanges.add,
        ),
      );

      final tapPos = tester.getCenter(find.byType(ZoomableImage)) + const Offset(50, -40);
      await performDoubleTap(tester, tapPos);

      expect(controller.value.getMaxScaleOnAxis(), closeTo(2.5, 0.01));
      expect(lockChanges, isNotEmpty);
      expect(lockChanges.last, isTrue);

      await performDoubleTap(tester, tapPos);

      expect(controller.value.getMaxScaleOnAxis(), closeTo(1.0, 0.01));
      expect(lockChanges.last, isFalse);
    },
  );

  testWidgets(
    'two-finger pinch zooms in and locks scrolling, pinch back down unlocks',
    (tester) async {
      final controller = TransformationController();
      addTearDown(controller.dispose);
      final lockChanges = <bool>[];

      await tester.pumpWidget(
        buildHarness(
          controller: controller,
          onInteractionLockChanged: lockChanges.add,
        ),
      );

      final center = tester.getCenter(find.byType(ZoomableImage));
      final p1 = await tester.startGesture(center - const Offset(30, 0), pointer: 1);
      final p2 = await tester.startGesture(center + const Offset(30, 0), pointer: 2);
      await tester.pump();

      // While 2 fingers are down, scroll lock should already engage.
      expect(lockChanges.last, isTrue);

      // Spread fingers apart to zoom in.
      for (int i = 0; i < 6; i++) {
        await p1.moveBy(const Offset(-15, 0));
        await p2.moveBy(const Offset(15, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(controller.value.getMaxScaleOnAxis(), greaterThan(1.5));
      expect(lockChanges.last, isTrue);

      // Pinch fingers back together (without overlapping at 0px) to zoom back to minScale (1.0).
      for (int i = 0; i < 7; i++) {
        await p1.moveBy(const Offset(15, 0));
        await p2.moveBy(const Offset(-15, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }

      await p1.up();
      await p2.up();
      await tester.pumpAndSettle();

      expect(controller.value.getMaxScaleOnAxis(), closeTo(1.0, 0.05));
      expect(lockChanges.last, isFalse);
    },
  );

  testWidgets(
    'single tap fires onSingleTap at 1x and is ignored while zoomed in',
    (tester) async {
      final controller = TransformationController();
      addTearDown(controller.dispose);
      int singleTaps = 0;

      await tester.pumpWidget(
        buildHarness(
          controller: controller,
          onSingleTap: () => singleTaps++,
        ),
      );

      final center = tester.getCenter(find.byType(ZoomableImage));

      // Single tap at 1x.
      await tester.tapAt(center);
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
      expect(singleTaps, 1);

      // Zoom in via double tap.
      await performDoubleTap(tester, center);
      expect(controller.value.getMaxScaleOnAxis(), closeTo(2.5, 0.01));

      // Single tap while zoomed in must NOT trigger onSingleTap.
      await tester.tapAt(center);
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
      expect(singleTaps, 1);
    },
  );
}
