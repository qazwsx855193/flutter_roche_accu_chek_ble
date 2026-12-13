import 'dart:typed_data';

import 'package:ble_glucose/ble_glucose.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _b(List<int> bytes) => Uint8List.fromList(bytes);

/// 2026-12-14 00:25:00, little-endian year then month, day, h, m, s.
const _time = [0xEA, 0x07, 12, 14, 0, 25, 0];

void main() {
  group('sfloat', () {
    test('positive exponent and mantissa', () {
      expect(sfloat(0x0091), 145); // 145 × 10^0
      expect(sfloat(0x1012), 180); // 18 × 10^1
    });

    test('negative exponent', () {
      expect(sfloat(0xB091), closeTo(0.00145, 1e-12)); // 145 × 10^-5
    });

    test('negative mantissa', () {
      expect(sfloat(0x0FFF), -1);
    });

    test('special values are null', () {
      expect(sfloat(0x07FF), isNull); // NaN
      expect(sfloat(0x0800), isNull); // NRes
      expect(sfloat(0x07FE), isNull); // +infinity
      expect(sfloat(0x0802), isNull); // -infinity
    });
  });

  group('parseMeasurement', () {
    test('kg/L reading with time offset', () {
      final m = parseMeasurement(_b([0x03, 0x01, 0x00, ..._time, 0x00, 0x00, 0x91, 0xB0, 0x11]))!;
      expect(m.sequence, 1);
      expect(m.time, DateTime(2026, 12, 14, 0, 25));
      expect(m.mgPerDl, 145);
      expect(m.sampleType, 1);
      expect(m.sampleLocation, 1);
      expect(m.isControlSolution, isFalse);
      expect(m.contextFollows, isFalse);
    });

    test('the time offset moves the time', () {
      // +60 minutes, then -30 minutes.
      final later = parseMeasurement(_b([0x03, 0x02, 0x00, ..._time, 60, 0x00, 0x91, 0xB0, 0x11]))!;
      expect(later.time, DateTime(2026, 12, 14, 1, 25));
      final earlier = parseMeasurement(_b([0x03, 0x02, 0x00, ..._time, 0xE2, 0xFF, 0x91, 0xB0, 0x11]))!;
      expect(earlier.time, DateTime(2026, 12, 13, 23, 55));
    });

    test('mol/L reading is converted to mg/dL', () {
      // 8.0 mmol/L = 80 × 10^-4 mol/L.
      final m = parseMeasurement(_b([0x07, 0x05, 0x00, ..._time, 0x00, 0x00, 0x50, 0xC0, 0x11]))!;
      expect(m.mgPerDl, 144.1);
    });

    test('without the time offset field', () {
      final m = parseMeasurement(_b([0x02, 0x2A, 0x01, ..._time, 0x91, 0xB0, 0x11]))!;
      expect(m.sequence, 0x012A);
      expect(m.time, DateTime(2026, 12, 14, 0, 25));
      expect(m.mgPerDl, 145);
    });

    test('context flag, status and control solution', () {
      final m = parseMeasurement(_b([0x1B, 0x03, 0x00, ..._time, 0x00, 0x00, 0x91, 0xB0, 0x1A, 0x04, 0x00]))!;
      expect(m.contextFollows, isTrue);
      expect(m.sampleType, 10);
      expect(m.isControlSolution, isTrue);
      expect(m.sensorStatus, 4);
    });

    test('special value has no level', () {
      final m = parseMeasurement(_b([0x03, 0x04, 0x00, ..._time, 0x00, 0x00, 0xFF, 0x07, 0x11]))!;
      expect(m.mgPerDl, isNull);
    });

    test('no value field', () {
      final m = parseMeasurement(_b([0x01, 0x04, 0x00, ..._time, 0x00, 0x00]))!;
      expect(m.mgPerDl, isNull);
      expect(m.sampleType, isNull);
    });

    test('too short or a bad date is null', () {
      expect(parseMeasurement(_b([0x03, 0x01, 0x00, 0xEA, 0x07])), isNull);
      expect(parseMeasurement(_b([0x03, 0x01, 0x00, 0xEA, 0x07, 13, 14, 0, 25, 0, 0, 0, 0x91, 0xB0, 0x11])), isNull);
      expect(parseMeasurement(_b([0x03, 0x01, 0x00, ..._time, 0x00])), isNull);
    });
  });

  group('parseContext', () {
    test('meal only', () {
      final c = parseContext(_b([0x02, 0x01, 0x00, 0x01]))!;
      expect(c.sequence, 1);
      expect(c.meal, 'PREPRANDIAL');
      expect(c.carbohydrate, isNull);
    });

    test('carbohydrate and meal', () {
      final c = parseContext(_b([0x03, 0x07, 0x00, 0x03, 0x00, 0x00, 0x02]))!;
      expect(c.sequence, 7);
      expect(c.carbohydrate, 'DINNER');
      expect(c.meal, 'POSTPRANDIAL');
    });

    test('extended flags are skipped and tester read', () {
      final c = parseContext(_b([0x86, 0x02, 0x00, 0x00, 0x03, 0x21]))!;
      expect(c.meal, 'FASTING');
      expect(c.tester, 1);
      expect(c.health, 2);
    });

    test('unknown codes are null, short data is null', () {
      expect(parseContext(_b([0x02, 0x01, 0x00, 0x09]))!.meal, isNull);
      expect(parseContext(_b([0x02, 0x01])), isNull);
      expect(parseContext(_b([0x02, 0x01, 0x00])), isNull);
    });
  });

  group('Racp', () {
    test('only read requests', () {
      expect(Racp.all(), [0x01, 0x01]);
      expect(Racp.last(), [0x01, 0x06]);
      expect(Racp.count(), [0x04, 0x01]);
      expect(Racp.fromSequence(0x0123), [0x01, 0x03, 0x01, 0x23, 0x01]);
    });
  });

  group('resultFromMap', () {
    test('parses readings and response codes', () {
      final r = BleGlucose.resultFromMap({
        'error': null,
        'services': ['00001808-0000-1000-8000-00805f9b34fb'],
        'characteristics': <String>[],
        'measurements': [
          _b([0x13, 0x01, 0x00, ..._time, 0x00, 0x00, 0x91, 0xB0, 0x11]),
          _b([0x00]),
        ],
        'contexts': [
          _b([0x02, 0x01, 0x00, 0x01]),
        ],
        'racp': _b([0x06, 0x00, 0x01, 0x01]),
        'log': ['connect'],
      });
      expect(r.error, isNull);
      expect(r.hasGlucoseService, isTrue);
      expect(r.measurements, hasLength(1));
      expect(r.rawMeasurements, hasLength(2));
      expect(r.contextBySequence[1]!.meal, 'PREPRANDIAL');
      expect(r.racpCode, 1);
      expect(r.recordCount, isNull);
    });

    test('count response and missing fields', () {
      final r = BleGlucose.resultFromMap({
        'error': 'timeout',
        'racp': _b([0x05, 0x00, 0x2C, 0x01]),
      });
      expect(r.error, 'timeout');
      expect(r.recordCount, 300);
      expect(r.racpCode, isNull);
      expect(r.measurements, isEmpty);
      expect(r.hasGlucoseService, isFalse);
    });
  });
}
