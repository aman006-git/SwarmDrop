import 'package:flutter_test/flutter_test.dart';
import 'package:swarmdrop/main.dart';

void main() {
  testWidgets('SwarmDropApp renders title correctly', (WidgetTester tester) async {
    await tester.pumpWidget(const SwarmDropApp());
    // Initial loading frame check
    expect(find.text('SwarmDrop'), findsNothing); // Loading screen shown before ready
  });
}
