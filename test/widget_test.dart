import 'package:flutter_test/flutter_test.dart';
import 'package:teleprompter_flutter/main.dart';

void main() {
  testWidgets('TeleprompterApp builds cleanly', (WidgetTester tester) async {
    await tester.pumpWidget(const TeleprompterApp());
    expect(find.text('Teleprompter'), findsOneWidget);
  });
}
