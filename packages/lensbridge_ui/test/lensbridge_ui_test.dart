import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

void main() {
  Widget buildHarness({
    required ThemeData theme,
    required CameraLensInfo selectedLens,
    required bool portraitEnabled,
    required ValueChanged<CameraLensInfo> onLens,
    required ValueChanged<bool> onPortrait,
    double textScale = 1.0,
  }) {
    const snapshot = TelemetrySnapshot(
      phase: ContinuityPhase.streamingUsb,
      pairedDeviceName: 'Galaxy S24',
      transport: ConnectionTransport.usbAoa,
      encodedFps: 60,
      bitrateKbps: 14500,
      rttMs: 1.6,
      batteryPercent: 91,
      isCharging: true,
    );

    return MaterialApp(
      theme: theme,
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(LensBridgeSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const HairlineSectionCard(
                  title: 'Live Connection Health',
                  child: TelemetryPillStrip(snapshot: snapshot),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                HairlineSectionCard(
                  title: 'Optical Lenses',
                  child: OpticalLensSelector(
                    lenses: CameraLensInfo.standardPresets,
                    activeZoomRatio: selectedLens.zoomRatio,
                    onSelectLens: onLens,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                ContinuityEffectTile(
                  icon: Icons.portrait_rounded,
                  title: 'Portrait Bokeh',
                  subtitle: 'Apple Neural Engine depth segmentation',
                  enabled: portraitEnabled,
                  onChanged: onPortrait,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('supports lens selection, effect toggle, and 2.0x text scaling', (
    WidgetTester tester,
  ) async {
    var activeLens = CameraLensInfo.standardPresets[1];
    var portraitOn = false;

    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) => buildHarness(
          theme: LensBridgeTheme.dark(),
          selectedLens: activeLens,
          portraitEnabled: portraitOn,
          textScale: 2.0,
          onLens: (l) => setState(() => activeLens = l),
          onPortrait: (v) => setState(() => portraitOn = v),
        ),
      ),
    );

    expect(find.text('60 fps'), findsOneWidget);
    expect(find.text('14.5 Mb/s'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('0.5x'));
    await tester.pump();
    expect(activeLens.zoomRatio, closeTo(0.5, 0.01));

    await tester.ensureVisible(find.text('Portrait Bokeh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Portrait Bokeh'));
    await tester.pump();
    expect(portraitOn, isTrue);
  });

  for (final entry in <String, ThemeData>{
    'light': LensBridgeTheme.light(),
    'dark': LensBridgeTheme.dark(),
  }.entries) {
    testWidgets(
      'meets WCAG contrast and tap-target guidelines in ${entry.key} theme',
      (WidgetTester tester) async {
        final handle = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            buildHarness(
              theme: entry.value,
              selectedLens: CameraLensInfo.standardPresets[1],
              portraitEnabled: true,
              onLens: (_) {},
              onPortrait: (_) {},
            ),
          );

          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
        } finally {
          handle.dispose();
        }
      },
    );
  }

  testWidgets(
    'macOS pill strip shows received FPS, not the phone encoder FPS',
    (WidgetTester tester) async {
      const stalled = TelemetrySnapshot(
        phase: ContinuityPhase.streamingWifi,
        transport: ConnectionTransport.wifi5Ghz,
        encodedFps: 60,
        receivedFps: 0,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: LensBridgeTheme.dark(),
          home: const Scaffold(
            body: Column(
              children: <Widget>[
                TelemetryPillStrip(snapshot: stalled, showReceivedFps: true),
                TelemetryPillStrip(snapshot: stalled),
              ],
            ),
          ),
        ),
      );
      expect(find.text('0 fps'), findsOneWidget);
      expect(find.text('60 fps'), findsOneWidget);
    },
  );
}
