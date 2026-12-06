import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:silentsave/screens/home_screen.dart';

void main() {
  Widget buildHarness({
    required bool isConnected,
    required double textScale,
    required VoidCallback onStatusTap,
  }) {
    return MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(360, 744),
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          appBar: AppBar(
            title: HomeAppBarTitle(
              isConnected: isConnected,
              onStatusTap: onStatusTap,
            ),
            actions: [
              IconButton(
                icon: const Icon(Icons.settings),
                onPressed: () {},
              ),
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert),
                itemBuilder: (context) => const [],
              ),
              GestureDetector(
                onTap: () {},
                child: const IconButton(
                  icon: Icon(Icons.refresh),
                  onPressed: null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  testWidgets(
    'HomeAppBarTitle fits on 360dp width at 1.3x and 1.6x text scale without overflow',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 744));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var tapCount = 0;
      await tester.pumpWidget(
        buildHarness(
          isConnected: true,
          textScale: 1.3,
          onStatusTap: () => tapCount++,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('SilentSave'), findsOneWidget);
      expect(find.text('(C)'), findsOneWidget);

      await tester.tap(find.text('(C)'));
      await tester.pump();
      expect(tapCount, 1);

      await tester.pumpWidget(
        buildHarness(
          isConnected: false,
          textScale: 1.6,
          onStatusTap: () => tapCount++,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('SilentSave'), findsOneWidget);
      expect(find.text('(K)'), findsOneWidget);

      await tester.tap(find.text('(K)'));
      await tester.pump();
      expect(tapCount, 2);
    },
  );
}
