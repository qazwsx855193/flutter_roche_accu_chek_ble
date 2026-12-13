import 'package:ble_glucose/ble_glucose.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() => runApp(const ExampleApp());

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Glucose meter reader',
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        home: const ReaderPage(),
      );
}

class ReaderPage extends StatefulWidget {
  const ReaderPage({super.key});

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> {
  List<BleDevice> _devices = const [];
  BleDevice? _meter;
  bool _busy = false;
  String? _status;
  GlucoseReadResult? _result;

  @override
  void initState() {
    super.initState();
    _loadDevices();
  }

  Future<void> _loadDevices() async {
    try {
      if (!await BleGlucose.requestPermission()) {
        setState(() => _status = 'Bluetooth permission is needed to see paired devices.');
        return;
      }
      final devices = await BleGlucose.bondedDevices();
      setState(() {
        _devices = devices;
        _status = devices.isEmpty ? 'No paired devices. Pair the meter in the phone\'s Bluetooth settings first.' : null;
      });
    } on PlatformException catch (e) {
      setState(() => _status = e.message ?? e.code);
    }
  }

  Future<void> _read(Uint8List request) async {
    final meter = _meter;
    if (meter == null) return;
    setState(() {
      _busy = true;
      _status = 'Reading… Keep the meter awake.';
      _result = null;
    });
    try {
      final r = await BleGlucose.readRecords(meter.address, request);
      setState(() {
        _result = r;
        _status = _summary(r);
      });
    } on PlatformException catch (e) {
      setState(() => _status = e.message ?? e.code);
    } finally {
      setState(() => _busy = false);
    }
  }

  static String _summary(GlucoseReadResult r) {
    if (r.error == 'no_glucose_service') {
      return 'This device has no Bluetooth Glucose Profile, so it cannot be read.';
    }
    if (r.error == 'timeout' && r.services.isEmpty) {
      return 'Could not reach the meter. Make it send (measure, or start its wireless transfer) and try again.';
    }
    final count = r.recordCount;
    if (count != null) return 'The meter holds ${_records(count)}.';
    if (r.racpCode == 6) return 'The meter has no records.';
    final done = r.racpCode == 1 ? '' : ' (incomplete: ${r.error ?? 'no end-of-transfer from the meter'})';
    return 'Read ${_records(r.measurements.length)}$done.';
  }

  static String _records(int n) => n == 1 ? '1 record' : '$n records';

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final readings = result == null ? const <GlucoseMeasurement>[] : result.measurements.reversed.toList();
    final contexts = result?.contextBySequence ?? const <int, GlucoseContextInfo>{};
    return Scaffold(
      appBar: AppBar(
        title: const Text('Glucose meter reader'),
        actions: [IconButton(onPressed: _loadDevices, icon: const Icon(Icons.refresh), tooltip: 'Reload devices')],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          DropdownButtonFormField<BleDevice>(
            initialValue: _meter,
            decoration: const InputDecoration(labelText: 'Meter (paired devices)'),
            items: [
              for (final d in _devices)
                DropdownMenuItem(value: d, child: Text(d.alias == d.name ? d.name : '${d.alias} (${d.name})')),
            ],
            onChanged: (d) => setState(() => _meter = d),
          ),
          const SizedBox(height: 8),
          const Text('Before reading, make the meter send: take a measurement, or start its wireless transfer.'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: _meter == null || _busy ? null : () => _read(Racp.all()),
                child: const Text('Read all'),
              ),
              OutlinedButton(
                onPressed: _meter == null || _busy ? null : () => _read(Racp.last()),
                child: const Text('Read latest'),
              ),
              OutlinedButton(
                onPressed: _meter == null || _busy ? null : () => _read(Racp.count()),
                child: const Text('Count'),
              ),
            ],
          ),
          if (_busy) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
          if (_status != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_status!)),
          for (final m in readings) _ReadingTile(m, contexts[m.sequence]),
        ],
      ),
    );
  }
}

class _ReadingTile extends StatelessWidget {
  const _ReadingTile(this.m, this.context_);

  final GlucoseMeasurement m;
  final GlucoseContextInfo? context_;

  @override
  Widget build(BuildContext context) {
    final v = m.mgPerDl;
    final value = v == null ? '—' : '${v.round()} mg/dL (${(v / 18.0182).toStringAsFixed(1)} mmol/L)';
    final t = m.time;
    String two(int n) => n.toString().padLeft(2, '0');
    final time = '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
    final marks = [
      ?context_?.meal,
      ?context_?.carbohydrate,
      if (m.isControlSolution) 'CONTROL SOLUTION',
    ];
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(value),
      subtitle: Text([time, '#${m.sequence}', ...marks].join(' · ')),
    );
  }
}
