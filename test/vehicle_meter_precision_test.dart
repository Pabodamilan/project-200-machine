// Vehicle Meter precision: metres kept end to end, the 100 m odometer
// wheel (carry, forward-only, whole-km docs show a static 0), and the
// capped live interpolation between Traccar refreshes.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart'
    show AppTheme, kVehicleKmCacheCollection, totalDistanceKmFromPositions, UserDirectory;
import 'package:project_200_machine/vehicle_meter_logic.dart';
import 'package:project_200_machine/vehicle_meter_widgets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(UserDirectory.reset);

  group('precision', () {
    test('metres kept: 123456.789 m -> 123.457 km', () {
      final t = totalDistanceKmFromPositions([
        {'deviceId': 1, 'attributes': {'totalDistance': 123456.789}},
      ], 1)!;
      final u = applyTraccarTotal(null, t)!;
      expect(u.meterKm, 123.457);
      expect(u.traccarTotalKm, 123.457);
      final f = meterTraccarFields(vehicleNumber: 'X', update: u);
      expect((f['km'], f['meterKm'], f['traccarTotalKm']), (123.457, 123.457, 123.457));
    });

    test('offset math with decimals', () {
      const c = VehicleMeter(vehicleNumber: 'X', meterKm: 15400.25, traccarTotalKm: 15400.25, offsetKm: 0);
      final drop = applyTraccarTotal(c, 120.1)!;
      expect((drop.meterKm, drop.offsetKm), (15400.25, 15280.15));
      final next = applyTraccarTotal(
          VehicleMeter(vehicleNumber: 'X', meterKm: drop.meterKm, traccarTotalKm: 120.1, offsetKm: drop.offsetKm), 220.6)!;
      expect(next.meterKm, 15500.75);
      expect(manualMeter(c, 15000.4567).meterKm, 15000.457);
    });

    test('write policy thresholds unchanged on precise values', () {
      final now = DateTime(2026, 12, 4, 10);
      final stored = VehicleMeter(
          vehicleNumber: 'X', meterKm: 1000.123, offsetKm: 0, updatedAt: now.subtract(const Duration(minutes: 1)));
      MeterUpdate up(double m) => MeterUpdate(meterKm: m, traccarTotalKm: m, offsetKm: 0);
      expect(shouldWriteMeter(update: up(1000.522), stored: stored, now: now), isFalse);
      expect(shouldWriteMeter(update: up(1000.623), stored: stored, now: now), isTrue);
      expect(shouldWriteMeter(update: up(1000.2), stored: stored, now: now.add(const Duration(minutes: 10))), isTrue);
      expect(shouldWriteMeter(update: up(1000.1), stored: stored, now: now.add(const Duration(hours: 1))), isFalse);
    });

    test('old integer docs still read; decimals detected only when present', () {
      final old = VehicleMeter.fromMap({'vehicleNumber': 'X', 'km': 9000})!;
      expect(old.meterKm, 9000);
      expect(meterHasDecimals(old), isFalse);
      expect(meterHasDecimals(VehicleMeter.fromMap({'meterKm': 9000.4})), isTrue);
      expect(meterHasDecimals(VehicleMeter.fromMap({'meterKm': 9000.0, 'traccarTotalKm': 8000.25, 'offsetKm': 999.75})), isTrue);
    });

    test('display: floor to 0.1, digits match', () {
      expect(odometerTenthsKm(87450.96), 87450.9);
      expect(odometerTenthsKm(2.3), 2.3);
      expect(odometerTenthsKm(0.7), 0.7);
      expect(odometerTenthDigit(87450.96), 9);
      expect(odometerDigits(87450.96), '0087450');
      expect(odometerDigits(87450.9999996), '0087451');
    });
  });

  group('interpolation', () {
    final t0 = DateTime(2026, 12, 4, 10);
    test('speed x elapsed, capped at 20 s', () {
      expect(interpolateKm(baseKm: 100, baseAt: t0, speedKmh: 72, now: t0.add(const Duration(seconds: 10))), closeTo(100.2, 1e-9));
      expect(interpolateKm(baseKm: 100, baseAt: t0, speedKmh: 72, now: t0.add(const Duration(minutes: 5))), closeTo(100.4, 1e-9));
      expect(interpolateKm(baseKm: 100, baseAt: t0, speedKmh: 0, now: t0.add(const Duration(minutes: 5))), 100);
    });

    test('never backwards; hold when real < interpolated; real drop sets instantly', () {
      var s = odoOnReal(null, realKm: 100, now: t0, speedKmh: 72);
      s = odoOnTick(s, t0.add(const Duration(seconds: 20)));
      expect(s.shownKm, closeTo(100.4, 1e-9));
      s = odoOnTick(s, t0.add(const Duration(seconds: 5))); // clock odd: never backwards
      expect(s.shownKm, closeTo(100.4, 1e-9));
      final held = odoOnReal(s, realKm: 100.3, now: t0.add(const Duration(seconds: 21)), speedKmh: 72);
      expect(held.shownKm, closeTo(100.4, 1e-9));
      expect(odoOnTick(held, t0.add(const Duration(seconds: 23))).shownKm, closeTo(100.4, 1e-9)); // 100.3 + 0.04
      expect(odoOnTick(held, t0.add(const Duration(seconds: 27))).shownKm, closeTo(100.42, 1e-9)); // caught up
      expect(odoOnReal(s, realKm: 100.9, now: t0, speedKmh: 72).shownKm, 100.9); // snap forward
      expect(odoOnReal(s, realKm: 90, now: t0, speedKmh: 72).shownKm, 90); // Set meter lower
    });

    test('no interpolation when not moving (speed 0)', () {
      final s = odoOnReal(null, realKm: 100, now: t0);
      expect(s.interpolating, isFalse);
      expect(odoOnTick(s, t0.add(const Duration(seconds: 20))).shownKm, 100);
    });
  });

  group('cluster', () {
    late DateTime clock;
    late Map<String, dynamic>? livePos;
    late bool liveDown;
    Map<String, dynamic> pos(double totalKm, {double knots = 38.87689, bool ignition = true}) => {
          'deviceId': 7,
          'speed': knots, // 72 km/h
          'fixTime': clock.subtract(const Duration(seconds: 5)).toUtc().toIso8601String(),
          'attributes': {'totalDistance': totalKm * 1000, 'ignition': ignition},
        };

    Future<FakeFirebaseFirestore> pump(WidgetTester tester, Map<String, dynamic> meterDoc,
        {bool reducedMotion = false, Size size = const Size(1200, 900)}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('uA').set({'name': 'Tech', 'role': 'technical'});
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').set(meterDoc);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: MediaQuery(
          data: MediaQueryData(size: size, disableAnimations: reducedMotion),
          child: Scaffold(
            body: SingleChildScrollView(
              child: VehicleMeterCluster(
                vehicleNumber: 'WP-1111',
                traccarDeviceId: 7,
                gpsDeviceId: 'DEV7',
                firestoreOverride: db,
                currentUidOverride: 'uA',
                nowOverride: () => clock,
                showNextServices: false,
                positionsFetcher: () async {
                  if (liveDown) throw Exception('down');
                  return [?livePos];
                },
              ),
            ),
          ),
        ),
      ));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      return db;
    }

    setUp(() {
      clock = DateTime.utc(2026, 12, 4, 4, 30);
      livePos = null;
      liveDown = false;
    });

    Map<String, dynamic> doc(double km, {double? total, double offset = 0}) => {
          'vehicleNumber': 'WP-1111',
          'km': km,
          'meterKm': km,
          'traccarTotalKm': total ?? km - offset,
          'offsetKm': offset,
          'gpsDeviceId': 'DEV7',
          'updatedAt': Timestamp.fromDate(clock),
        };

    String wheel(WidgetTester tester, String prefix) => tester
        .widgetList<Text>(find.descendant(
            of: find.byWidgetPredicate(
                (w) => w.key is ValueKey<String> && (w.key as ValueKey<String>).value.startsWith('$prefix-')),
            matching: find.byType(Text)))
        .last
        .data!;
    String reading(WidgetTester tester) =>
        '${[for (var i = 0; i < 7; i++) wheel(tester, 'meter-digit-$i')].join()}.${wheel(tester, 'meter-tenth')}';

    // Advance the fake clock with the cluster's 1 s ticker.
    Future<void> drive(WidgetTester tester, Duration d) async {
      for (var ms = 0; ms < d.inMilliseconds; ms += 1000) {
        clock = clock.add(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
      }
    }

    testWidgets('carry 87450.9 -> 87451.0 rolls and completes', (tester) async {
      liveDown = true;
      final db = await pump(tester, doc(87450.9));
      expect(reading(tester), '0087450.9');
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'meterKm': 87451.0, 'km': 87451.0});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      // Mid-roll: tenth 9 -> 0 and the last km digit 0 -> 1 together.
      expect(find.byKey(const ValueKey('meter-tenth-9')), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-tenth-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-digit-6-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-digit-6-1')), findsOneWidget);
      await tester.pumpAndSettle();
      expect(reading(tester), '0087451.0');
      expect(find.byKey(const ValueKey('meter-tenth-9')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('never rolls backwards: a lower value sets instantly', (tester) async {
      liveDown = true;
      final db = await pump(tester, doc(87451.4));
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'meterKm': 87450.5, 'km': 87450.5});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('meter-tenth-4')), findsNothing);
      expect(find.byKey(const ValueKey('meter-digit-6-1')), findsNothing);
      expect(reading(tester), '0087450.5');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('reduced motion: instant', (tester) async {
      liveDown = true;
      final db = await pump(tester, doc(87450.9), reducedMotion: true);
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'meterKm': 87451.0, 'km': 87451.0});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('meter-tenth-9')), findsNothing);
      expect(reading(tester), '0087451.0');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('older whole-km doc: tenth wheel is a static 0', (tester) async {
      liveDown = true;
      final db = await pump(tester, {'vehicleNumber': 'WP-1111', 'km': 15400, 'updatedAt': Timestamp.fromDate(clock)});
      expect(reading(tester), '0015400.0');
      final t0 = tester.widget<Text>(find.descendant(of: find.byKey(const ValueKey('meter-tenth-0')), matching: find.byType(Text)));
      expect(t0.style!.color, const Color(0xFF94A3B8)); // muted = not a real decimal
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'km': 15401});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('meter-tenth-0')), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key as ValueKey<String>).value.startsWith('meter-tenth-') && (w.key as ValueKey<String>).value != 'meter-tenth-0'),
          findsNothing);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('moving: interpolates by speed, capped at 20 s, holds for a lower real value, snaps up',
        (tester) async {
      livePos = pos(1000.0);
      await pump(tester, doc(1000.0));
      expect(reading(tester), '0001000.0');
      await drive(tester, const Duration(seconds: 5)); // 72 km/h x 5 s = 100 m
      await tester.pumpAndSettle();
      expect(reading(tester), '0001000.1');
      await drive(tester, const Duration(seconds: 9)); // 14 s -> 280 m (next poll at 15 s)
      await tester.pumpAndSettle();
      expect(reading(tester), '0001000.2');
      // The 15 s refresh brings a LOWER real total than shown: hold.
      livePos = pos(1000.25);
      await drive(tester, const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(reading(tester), '0001000.2');
      // Real value jumps ahead: snap forward.
      livePos = pos(1000.95);
      await drive(tester, const Duration(seconds: 15));
      await tester.pumpAndSettle();
      final r = reading(tester);
      expect(double.parse(r) >= 1000.9, isTrue, reason: r);
      // Cap: no new real value for a long time -> at most +20 s of driving.
      liveDown = true; // stops the base moving; offline = no interpolation
      await drive(tester, const Duration(seconds: 15));
      await tester.pumpAndSettle();
      final capped = double.parse(reading(tester));
      await drive(tester, const Duration(seconds: 40));
      await tester.pumpAndSettle();
      expect(double.parse(reading(tester)), capped); // offline: frozen
      expect(capped <= 1000.95 + 0.4 + 0.1, isTrue);
      await tester.pumpWidget(const SizedBox()); // disposes both timers (else "Timer still pending")
    });

    testWidgets('cap: interpolation never passes last total + speed x 20 s', (tester) async {
      livePos = pos(500.0);
      await pump(tester, doc(500.0));
      await drive(tester, const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(reading(tester), '0000500.1'); // 100 m
      // The clock jumps a minute before the next real value: one tick is
      // capped at 20 s of driving = 400 m.
      clock = clock.add(const Duration(seconds: 60));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(reading(tester), '0000500.4');
      await tester.pumpWidget(const SizedBox());
    });

    for (final state in ['idle', 'stopped', 'offline']) {
      testWidgets('no interpolation when $state', (tester) async {
        if (state == 'offline') {
          liveDown = true;
        } else {
          livePos = pos(700.0, knots: 0, ignition: state == 'idle');
        }
        await pump(tester, doc(700.0));
        expect(find.text(state.toUpperCase()), findsWidgets);
        await drive(tester, const Duration(seconds: 10));
        await tester.pumpAndSettle();
        expect(reading(tester), '0000700.0');
        await tester.pumpWidget(const SizedBox());
      });
    }

    for (final size in const [Size(390, 844), Size(768, 1024), Size(1200, 900), Size(390, 360)]) {
      testWidgets('layout with tenth wheel at ${size.width.toInt()}x${size.height.toInt()}', (tester) async {
        livePos = pos(9999999.9);
        await pump(tester, doc(9999999.9), size: size);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('meter-tenth-9')), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });
}
