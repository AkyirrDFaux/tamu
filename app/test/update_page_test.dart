import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/ui/update_page.dart';

import 'support/route_fakes.dart';

void main() {
  testWidgets('update page lays out and gates the Update button', (
    tester,
  ) async {
    // The page is a tall ListView; give it a surface big enough to build every card.
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // A host with nothing attached: the layout is the subject, not the route.
    await tester.pumpWidget(
      MaterialApp(home: UpdatePage(detector: fakeRouteDetector())),
    );
    await tester.pumpAndSettle();

    // The guide, target, package and log sections all render.
    expect(find.text('How to update'), findsOneWidget);
    expect(find.text('Target'), findsOneWidget);
    expect(find.text('Package'), findsOneWidget);
    expect(find.text('Log'), findsOneWidget);
    expect(find.text('Choose package'), findsOneWidget);

    // Without a chosen package (and with no link) the Update button is disabled.
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Update'),
    );
    expect(button.onPressed, isNull);
  });
}
