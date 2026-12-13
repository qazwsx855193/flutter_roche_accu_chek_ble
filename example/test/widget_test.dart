import 'package:ble_glucose_example/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('lists the paired devices and reads the chosen one', (tester) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ble_glucose'), (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'requestPermission':
          return true;
        case 'bondedDevices':
          return [
            {'name': 'meter+00000001', 'alias': 'My meter', 'address': 'AA:BB:CC:DD:EE:01'},
          ];
        case 'readRecords':
          return {
            'services': ['00001808-0000-1000-8000-00805f9b34fb'],
            // Sequence 7, 2026-12-14 08:30:00, 95 mg/dL (kg/L SFLOAT 95e-5), capillary blood.
            'measurements': [
              Uint8List.fromList([0x02, 0x07, 0x00, 0xEA, 0x07, 12, 14, 8, 30, 0, 0x5F, 0xB0, 0x11]),
            ],
            'racp': Uint8List.fromList([0x06, 0x00, 0x01, 0x01]),
          };
      }
      return null;
    });

    await tester.pumpWidget(const ExampleApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Meter (paired devices)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('My meter (meter+00000001)').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Read all'));
    await tester.pumpAndSettle();

    expect(calls, containsAllInOrder(['requestPermission', 'bondedDevices', 'readRecords']));
    expect(find.text('Read 1 record.'), findsOneWidget);
    expect(find.text('95 mg/dL (5.3 mmol/L)'), findsOneWidget);
    expect(find.textContaining('2026-12-14 08:30'), findsOneWidget);
  });
}
