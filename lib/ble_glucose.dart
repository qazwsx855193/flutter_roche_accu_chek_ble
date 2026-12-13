import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A paired Bluetooth LE device that may be a glucose meter.
@immutable
class BleDevice {
  const BleDevice({required this.name, required this.address, String? alias}) : alias = alias ?? name;

  /// The name the device reports (a meter's usually carries its serial).
  final String name;

  /// The name the user gave it in the phone's Bluetooth settings; [name] when
  /// none.
  final String alias;
  final String address;

  @override
  String toString() => '$name ($address)';
}

/// One reading from the Glucose Measurement characteristic (0x2A18).
@immutable
class GlucoseMeasurement {
  const GlucoseMeasurement({
    required this.sequence,
    required this.time,
    required this.mgPerDl,
    this.sampleType,
    this.sampleLocation,
    this.sensorStatus,
    this.contextFollows = false,
  });

  /// The meter's record number; it only grows, so it marks what was read.
  final int sequence;

  /// When it was taken, by the meter's clock (with its time offset applied).
  final DateTime time;

  /// Null when the meter sent no value or a special one (NaN, out of range).
  final double? mgPerDl;

  /// 1 capillary whole blood … 10 control solution (see [isControlSolution]).
  final int? sampleType;
  final int? sampleLocation;

  /// Sensor status annunciation bits, when sent (e.g. strip insertion error).
  final int? sensorStatus;

  /// Whether a Glucose Measurement Context with the same sequence follows.
  final bool contextFollows;

  /// Control-solution tests check the meter, not the person.
  bool get isControlSolution => sampleType == 10;
}

/// What the meter knows about a reading's meal, from the Glucose Measurement
/// Context characteristic (0x2A34).
@immutable
class GlucoseContextInfo {
  const GlucoseContextInfo({required this.sequence, this.carbohydrate, this.meal, this.tester, this.health});

  final int sequence;

  /// BREAKFAST, LUNCH, DINNER, SNACK, DRINK, SUPPER, BRUNCH or null.
  final String? carbohydrate;

  /// PREPRANDIAL, POSTPRANDIAL, FASTING, CASUAL, BEDTIME or null.
  final String? meal;
  final int? tester;
  final int? health;
}

/// What one read returned: the parsed readings plus enough raw detail to see
/// what the meter offers.
@immutable
class GlucoseReadResult {
  const GlucoseReadResult({
    required this.error,
    required this.services,
    required this.characteristics,
    required this.measurements,
    required this.contexts,
    required this.rawMeasurements,
    required this.rawContexts,
    required this.racpResponse,
    required this.log,
  });

  /// Null when the meter answered the request; otherwise what went wrong
  /// (e.g. "timeout", "no_glucose_service", "disconnected (status 133)").
  final String? error;
  final List<String> services;
  final List<String> characteristics;
  final List<GlucoseMeasurement> measurements;
  final List<GlucoseContextInfo> contexts;
  final List<Uint8List> rawMeasurements;
  final List<Uint8List> rawContexts;
  final Uint8List? racpResponse;
  final List<String> log;

  bool get hasGlucoseService => services.any((s) => s.toLowerCase().startsWith('00001808-'));

  /// The RACP response code: 1 success, 6 no records found, others errors;
  /// null when no response came.
  int? get racpCode {
    final r = racpResponse;
    if (r == null || r.length < 4 || r[0] != 0x06) return null;
    return r[3];
  }

  /// The record count from a "report number of records" request.
  int? get recordCount {
    final r = racpResponse;
    if (r == null || r.length < 4 || r[0] != 0x05) return null;
    return r[2] | (r[3] << 8);
  }

  /// Context for each reading, by sequence.
  Map<int, GlucoseContextInfo> get contextBySequence => {for (final c in contexts) c.sequence: c};
}

/// Record Access Control Point requests. Only read requests exist here: the
/// meter's records are never deleted.
abstract final class Racp {
  static Uint8List all() => Uint8List.fromList([0x01, 0x01]);
  static Uint8List last() => Uint8List.fromList([0x01, 0x06]);
  static Uint8List count() => Uint8List.fromList([0x04, 0x01]);

  /// Records with a sequence number of at least [sequence].
  static Uint8List fromSequence(int sequence) =>
      Uint8List.fromList([0x01, 0x03, 0x01, sequence & 0xff, (sequence >> 8) & 0xff]);
}

/// Reads stored readings from a paired meter over the Bluetooth Glucose
/// Profile.
class BleGlucose {
  BleGlucose._();

  static const _channel = MethodChannel('ble_glucose');

  static Future<bool> hasPermission() async => await _channel.invokeMethod<bool>('hasPermission') ?? false;

  /// Asks for the Bluetooth connect permission when needed; true once granted.
  static Future<bool> requestPermission() async =>
      await _channel.invokeMethod<bool>('requestPermission') ?? false;

  /// Paired LE devices; meters usually have a recognisable name.
  static Future<List<BleDevice>> bondedDevices() async {
    final raw = await _channel.invokeListMethod<Object?>('bondedDevices') ?? const [];
    return [
      for (final e in raw)
        if (e is Map)
          BleDevice(
            name: '${e['name'] ?? ''}',
            alias: e['alias'] is String && (e['alias'] as String).isNotEmpty ? e['alias'] as String : null,
            address: '${e['address'] ?? ''}',
          ),
    ];
  }

  /// Whether the phone can wake the app when the meter appears (Android 13+
  /// with companion device support).
  static Future<bool> companionSupported() async =>
      await _channel.invokeMethod<bool>('companionSupported') ?? false;

  /// Addresses of the meters the app is associated with, upper case.
  static Future<List<String>> associations() async =>
      [for (final a in await _channel.invokeListMethod<Object?>('associations') ?? const []) '$a'];

  /// Associates [address] so that the system wakes the app when it appears.
  /// Shows the system's confirmation, which finds the meter only while it is
  /// advertising. True once associated, false when the user closed it.
  static Future<bool> associate(String address) async =>
      await _channel.invokeMethod<bool>('associate', {'address': address}) ?? false;

  /// Stops waking the app for [address].
  static Future<void> disassociate(String address) =>
      _channel.invokeMethod<void>('disassociate', {'address': address});

  /// Tells the background service that its read is finished.
  static Future<void> backgroundDone() => _channel.invokeMethod<void>('backgroundDone');

  /// Connects to [address], sends [racp] and collects what comes back.
  /// The meter has to be awake (just measured, or its send button pressed).
  static Future<GlucoseReadResult> readRecords(
    String address,
    Uint8List racp, {
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final raw = await _channel.invokeMapMethod<String, Object?>('readRecords', {
      'address': address,
      'racp': racp,
      'timeoutMs': timeout.inMilliseconds,
    });
    return resultFromMap(raw ?? const {});
  }

  /// Turns what the platform side sends into a [GlucoseReadResult].
  @visibleForTesting
  static GlucoseReadResult resultFromMap(Map<String, Object?> raw) {
    List<Uint8List> bytes(Object? v) => [
      for (final e in (v as List?) ?? const []) if (e is Uint8List) e,
    ];
    List<String> strings(Object? v) => [for (final e in (v as List?) ?? const []) '$e'];
    final rawMeasurements = bytes(raw['measurements']);
    final rawContexts = bytes(raw['contexts']);
    return GlucoseReadResult(
      error: raw['error'] as String?,
      services: strings(raw['services']),
      characteristics: strings(raw['characteristics']),
      measurements: [for (final b in rawMeasurements) ?parseMeasurement(b)],
      contexts: [for (final b in rawContexts) ?parseContext(b)],
      rawMeasurements: rawMeasurements,
      rawContexts: rawContexts,
      racpResponse: raw['racp'] as Uint8List?,
      log: strings(raw['log']),
    );
  }
}

/// IEEE-11073 16-bit SFLOAT: 4-bit signed exponent, 12-bit signed mantissa.
/// Null for the special values (NaN, NRes, ±infinity, reserved).
double? sfloat(int raw) {
  final mantissa = raw & 0x0fff;
  if (mantissa >= 0x07fe && mantissa <= 0x0802) return null;
  final m = mantissa >= 0x0800 ? mantissa - 0x1000 : mantissa;
  final e4 = (raw >> 12) & 0x0f;
  final e = e4 >= 8 ? e4 - 16 : e4;
  var value = m.toDouble();
  if (e > 0) {
    for (var i = 0; i < e; i++) {
      value *= 10;
    }
  } else {
    for (var i = 0; i < -e; i++) {
      value /= 10;
    }
  }
  return value;
}

/// Parses a Glucose Measurement (0x2A18); null when it is too short.
GlucoseMeasurement? parseMeasurement(Uint8List b) {
  if (b.length < 10) return null;
  final flags = b[0];
  final timeOffsetPresent = flags & 0x01 != 0;
  final valuePresent = flags & 0x02 != 0;
  final molPerLitre = flags & 0x04 != 0;
  final statusPresent = flags & 0x08 != 0;
  final contextFollows = flags & 0x10 != 0;
  var i = 1;
  int u16() {
    final v = b[i] | (b[i + 1] << 8);
    i += 2;
    return v;
  }

  final sequence = u16();
  final year = u16();
  final month = b[i++];
  final day = b[i++];
  final hour = b[i++];
  final minute = b[i++];
  final second = b[i++];
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  var time = DateTime(year, month, day, hour, minute, second);
  if (timeOffsetPresent) {
    if (b.length < i + 2) return null;
    final raw = u16();
    final offset = raw >= 0x8000 ? raw - 0x10000 : raw;
    time = time.add(Duration(minutes: offset));
  }
  double? mgPerDl;
  int? sampleType;
  int? sampleLocation;
  if (valuePresent) {
    if (b.length < i + 3) return null;
    final value = sfloat(u16());
    final typeLocation = b[i++];
    sampleType = typeLocation & 0x0f;
    sampleLocation = typeLocation >> 4;
    if (value != null) {
      // kg/L → mg/dL is ×100 000; mol/L → mmol/L ×1000, then ×18.0182.
      mgPerDl = molPerLitre ? value * 1000 * 18.0182 : value * 100000;
      mgPerDl = (mgPerDl * 10).roundToDouble() / 10;
    }
  }
  int? status;
  if (statusPresent && b.length >= i + 2) status = u16();
  return GlucoseMeasurement(
    sequence: sequence,
    time: time,
    mgPerDl: mgPerDl,
    sampleType: sampleType,
    sampleLocation: sampleLocation,
    sensorStatus: status,
    contextFollows: contextFollows,
  );
}

const _carbohydrates = {
  1: 'BREAKFAST',
  2: 'LUNCH',
  3: 'DINNER',
  4: 'SNACK',
  5: 'DRINK',
  6: 'SUPPER',
  7: 'BRUNCH',
};
const _meals = {1: 'PREPRANDIAL', 2: 'POSTPRANDIAL', 3: 'FASTING', 4: 'CASUAL', 5: 'BEDTIME'};

/// Parses a Glucose Measurement Context (0x2A34); null when it is too short.
GlucoseContextInfo? parseContext(Uint8List b) {
  if (b.length < 3) return null;
  final flags = b[0];
  var i = 1;
  final sequence = b[i] | (b[i + 1] << 8);
  i += 2;
  if (flags & 0x80 != 0) i += 1; // extended flags
  String? carbohydrate;
  if (flags & 0x01 != 0) {
    if (b.length < i + 3) return null;
    carbohydrate = _carbohydrates[b[i]];
    i += 3; // id + SFLOAT grams
  }
  String? meal;
  if (flags & 0x02 != 0) {
    if (b.length < i + 1) return null;
    meal = _meals[b[i]];
    i += 1;
  }
  int? tester;
  int? health;
  if (flags & 0x04 != 0) {
    if (b.length < i + 1) return null;
    tester = b[i] & 0x0f;
    health = b[i] >> 4;
    i += 1;
  }
  return GlucoseContextInfo(sequence: sequence, carbohydrate: carbohydrate, meal: meal, tester: tester, health: health);
}

/// Hex for logs, e.g. "1b0100ea07".
String hex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
