// Vehicle Meter: monotonic meter + offset (applyTraccarTotal), write
// policy, service-due cycles on the meter, Set / Raise meter (audit
// event), and the digital cluster widget.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart'
    show
        AppTheme,
        computeScheduleStatus,
        computeNextMilestone,
        scheduleMilestoneKm,
        ServiceItemDueStatus,
        ServiceProvisionalState,
        ServiceRecordStatus,
        kVehicleKmCacheCollection,
        UserDirectory;
import 'package:project_200_machine/vehicle_meter_logic.dart';
import 'package:project_200_machine/vehicle_meter_widgets.dart';

VehicleMeter _m(double meter, {double? total, double? offset, String source = 'traccar', String? dev, DateTime? at}) =>
    VehicleMeter(
      vehicleNumber: 'WP-1111',
      meterKm: meter,
      traccarTotalKm: total,
      offsetKm: offset,
      source: source,
      gpsDeviceId: dev,
      updatedAt: at,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(UserDirectory.reset);

  group('applyTraccarTotal', () {
    test('first write: meter = total (+ base)', () {
      final u = applyTraccarTotal(null, 1200)!;
      expect(u.meterKm, 1200);
      expect(u.offsetKm, 0);
      expect(applyTraccarTotal(null, 1200, baseKm: 300)!.meterKm, 1500);
    });

    test('normal increase follows total + offset', () {
      final u = applyTraccarTotal(_m(15400, total: 15400, offset: 0), 15410.5)!;
      expect(u.meterKm, 15410.5);
      expect(u.offsetChanged, isFalse);
    });

    test('tiny decrease (jitter) changes nothing', () {
      expect(applyTraccarTotal(_m(15400, total: 15400, offset: 0), 15399.6), isNull);
    });

    test('big drop: offset adjusts, meter never decreases, then continues', () {
      final c = _m(15400, total: 15400, offset: 0);
      final u = applyTraccarTotal(c, 120)!;
      expect(u.meterKm, 15400);
      expect(u.offsetKm, 15280);
      expect(u.reanchored, isTrue);
      final next = applyTraccarTotal(_m(u.meterKm, total: 120, offset: u.offsetKm), 220)!;
      expect(next.meterKm, 15500);
    });

    test('device swap re-anchors (even to a HIGHER total), meter unchanged', () {
      final u = applyTraccarTotal(_m(15400, total: 15400, offset: 0, dev: 'A'), 300000, gpsDeviceId: 'B')!;
      expect(u.meterKm, 15400);
      expect(u.offsetKm, 15400 - 300000);
      expect(applyTraccarTotal(_m(u.meterKm, total: 300000, offset: u.offsetKm, dev: 'B'), 300010, gpsDeviceId: 'B')!.meterKm,
          15410);
    });

    test('never 0 / never a bad reading', () {
      expect(applyTraccarTotal(_m(15400, total: 15400, offset: 0), 0), isNull);
      expect(applyTraccarTotal(_m(15400, total: 15400, offset: 0), -5), isNull);
      expect(applyTraccarTotal(null, 0), isNull);
      expect(applyTraccarTotal(_m(15400, total: 15400, offset: 0), double.nan), isNull);
    });

    test('old doc (km only) keeps working; manual base anchors on the first total', () {
      final legacy = VehicleMeter.fromMap({'vehicleNumber': 'WP-1111', 'km': 9000.0})!;
      expect(legacy.meterKm, 9000);
      expect(applyTraccarTotal(legacy, 9001)!.meterKm, 9001);
      final manual = _m(52000, source: 'manual');
      final u = applyTraccarTotal(manual, 800)!;
      expect(u.meterKm, 52000);
      expect(u.offsetKm, 51200);
      expect(meterKmForLiveTotal(_m(52000, total: 800, offset: 51200), 850), 52050);
    });
  });

  group('write policy', () {
    final now = DateTime(2026, 12, 4, 10);
    final stored = _m(1000, total: 1000, offset: 0, at: now.subtract(const Duration(minutes: 2)));
    MeterUpdate up(double m, {bool changed = false}) =>
        MeterUpdate(meterKm: m, traccarTotalKm: m, offsetKm: 0, offsetChanged: changed);

    test('0.4 km no, 0.5 km yes, heartbeat 10 min yes, never lower, offset change yes', () {
      expect(shouldWriteMeter(update: up(1000.4), stored: stored, now: now), isFalse);
      expect(shouldWriteMeter(update: up(1000.5), stored: stored, now: now), isTrue);
      expect(shouldWriteMeter(update: up(1000.1), stored: stored, now: now.add(const Duration(minutes: 8))), isTrue);
      expect(shouldWriteMeter(update: up(999), stored: stored, now: now.add(const Duration(hours: 1))), isFalse);
      expect(shouldWriteMeter(update: up(1000, changed: true), stored: stored, now: now), isTrue);
      expect(shouldWriteMeter(update: up(5), stored: null, now: now), isTrue);
    });

    test('5-min client throttle', () {
      expect(clientMayWriteMeter(null, now), isTrue);
      expect(clientMayWriteMeter(now.subtract(const Duration(minutes: 4)), now), isFalse);
      expect(clientMayWriteMeter(now.subtract(const Duration(minutes: 5)), now), isTrue);
    });
  });

  group('service due on the meter', () {
    final now = DateTime(2026, 12, 4);
    Map<String, dynamic> approved(double milestone, double done) => {
          'status': ServiceRecordStatus.approved,
          'milestoneKm': milestone,
          'doneKm': done,
          'serviceDate': DateTime(2026, 1, 1).add(Duration(days: milestone ~/ 100)),
        };
    ({String status, double? due, double? rem, bool done, String prov}) due(
      double meter, {
      required double interval,
      double? first,
      bool repeats = true,
      List<Map<String, dynamic>> records = const [],
      Map<String, dynamic>? pending,
    }) {
      final d = computeScheduleStatus(
        scheduleId: 's',
        scheduleName: 'S',
        intervalKm: interval,
        warnBeforeKm: 1000,
        approvedRecords: records,
        pendingOrReturned: pending,
        currentKm: meter,
        now: now,
        firstKm: first,
        repeats: repeats,
      );
      return (status: d.status, due: d.milestoneKm, rem: d.kmRemaining, done: d.oneTimeDone, prov: d.provisional);
    }

    test('(a) first 2700 then every +1700', () {
      expect([for (var k = 1; k <= 4; k++) scheduleMilestoneKm(k, intervalKm: 1700, firstKm: 2700)],
          [2700, 4400, 6100, 7800]);
      var r = due(2699, interval: 1700, first: 2700);
      expect((r.status, r.due, r.rem), (ServiceItemDueStatus.dueSoon, 2700, 1));
      r = due(2701, interval: 1700, first: 2700);
      expect((r.status, r.due, r.rem), (ServiceItemDueStatus.overdue, 2700, -1));
      final one = [approved(2700, 2900)]; // done late, at 2900
      r = due(4399, interval: 1700, first: 2700, records: one);
      expect((r.status, r.due, r.rem), (ServiceItemDueStatus.dueSoon, 4400, 1)); // milestone-based, not 2900 + 1700
      r = due(4401, interval: 1700, first: 2700, records: one);
      expect((r.status, r.due), (ServiceItemDueStatus.overdue, 4400));
      r = due(6101, interval: 1700, first: 2700, records: [...one, approved(4400, 4400)]);
      expect((r.status, r.due, r.rem), (ServiceItemDueStatus.overdue, 6100, -1));
      // 4400 never done and 6100 passed too: a whole cycle skipped.
      expect(due(6101, interval: 1700, first: 2700, records: one).status, ServiceItemDueStatus.missed);
    });

    test('(b) every 12500 (no first km = unchanged old rule)', () {
      var r = due(12499, interval: 12500);
      expect((r.status, r.due), (ServiceItemDueStatus.dueSoon, 12500));
      expect(due(12501, interval: 12500).status, ServiceItemDueStatus.overdue);
      final one = [approved(12500, 12600)];
      r = due(24999, interval: 12500, records: one);
      expect((r.status, r.due, r.rem), (ServiceItemDueStatus.dueSoon, 25000, 1));
      expect(due(25001, interval: 12500, records: one).status, ServiceItemDueStatus.overdue);
      // Same as before the first-km field: k * interval.
      for (final k in [1, 2, 3]) {
        expect(scheduleMilestoneKm(k, intervalKm: 5000), 5000.0 * k);
      }
      final m = computeNextMilestone(
          intervalKm: 5000, warnBeforeKm: 1000, completedMilestoneNumbers: {1, 2}, currentKm: 14200, now: now);
      expect((m.milestoneKm, m.status), (15000, 'DUE_SOON'));
    });

    test('(c) one-time at 45000', () {
      expect(due(44999, interval: 45000, first: 45000, repeats: false).status, ServiceItemDueStatus.dueSoon);
      expect(due(45001, interval: 45000, first: 45000, repeats: false).status, ServiceItemDueStatus.overdue);
      expect(due(95000, interval: 45000, first: 45000, repeats: false).status, ServiceItemDueStatus.overdue); // never MISSED
      final r = due(200000, interval: 45000, first: 45000, repeats: false, records: [approved(45000, 45300)]);
      expect((r.status, r.done, r.rem), (ServiceItemDueStatus.ok, true, null));
      // Repeating 45000 (as configured): 45000, 90000, ...
      expect(due(89999, interval: 45000, records: [approved(45000, 45000)]).due, 90000);
    });

    test('only APPROVED moves the schedule; SUBMITTED / RETURNED do not', () {
      final sub = due(2701, interval: 1700, first: 2700, pending: {'status': ServiceRecordStatus.submitted});
      expect((sub.status, sub.due, sub.prov),
          (ServiceItemDueStatus.ok, 2700, ServiceProvisionalState.awaitingApproval));
      final ret = due(2600, interval: 1700, first: 2700, pending: {'status': ServiceRecordStatus.returned});
      expect((ret.status, ret.due, ret.prov), (ServiceItemDueStatus.overdue, 2700, ServiceProvisionalState.returned));
    });

    test('a truck whose Traccar total was reset still gets the right due via the offset', () {
      // Meter 15400; Traccar restarts at 120. Raw total would say 12380 km to go.
      final after = applyTraccarTotal(_m(15400, total: 15400, offset: 0), 120)!;
      final meter = meterKmForLiveTotal(_m(after.meterKm, total: 120, offset: after.offsetKm), 220);
      expect(meter, 15500);
      final r = due(meter, interval: 12500, records: [approved(12500, 12500)]);
      expect((r.due, r.rem, r.status), (25000, 9500, ServiceItemDueStatus.ok));
    });
  });

  group('set / raise meter', () {
    test('permissions: set = admin / owner only; raise = + SERVICE_DO', () {
      expect(canSetVehicleMeter({'role': 'admin'}), isTrue);
      expect(canSetVehicleMeter({'role': 'owner'}), isTrue);
      expect(canSetVehicleMeter({'role': 'management'}), isFalse);
      expect(canSetVehicleMeter({'role': 'technical', 'repairPermissions': ['SERVICE_DO']}), isFalse);
      expect(canRaiseVehicleMeter({'role': 'technical', 'repairPermissions': ['SERVICE_DO']}), isTrue);
      expect(canRaiseVehicleMeter({'role': 'technical', 'repairPermissions': ['SERVICE_VIEW']}), isFalse);
      expect(canRaiseVehicleMeter({'role': 'driver', 'repairPermissions': ['SERVICE_DO']}), isFalse);
    });

    test('validation: reason required, > 0, 7 digits', () {
      expect(validateSetMeter(newMeterKm: 15000, reason: 'ok'), contains('Reason'));
      expect(validateSetMeter(newMeterKm: 0, reason: 'fixing'), contains('more than 0'));
      expect(validateSetMeter(newMeterKm: null, reason: 'fixing'), isNotNull);
      expect(validateSetMeter(newMeterKm: 10000000, reason: 'fixing'), contains('7 digits'));
      expect(validateSetMeter(newMeterKm: 15000, reason: 'odo photo'), isNull);
    });

    test('set can lower; offset recomputed; audit event; next total continues', () async {
      final db = FakeFirebaseFirestore();
      final ref = db.collection(kVehicleKmCacheCollection).doc('WP-1111');
      await ref.set({'vehicleNumber': 'WP-1111', 'km': 15400.0, 'meterKm': 15400.0, 'traccarTotalKm': 15400.0, 'offsetKm': 0.0});
      await writeManualVehicleMeter(
          db: db, vehicleNumber: 'WP-1111', newMeterKm: 15000, reason: 'odometer photo', kind: 'set', uid: 'uA', userName: 'Admin');
      final d = (await ref.get()).data()!;
      expect((d['meterKm'], d['km'], d['offsetKm'], d['source'], d['updatedBy']), (15000.0, 15000.0, -400.0, 'manual', 'uA'));
      final ev = (await ref.collection('events').get()).docs.single.data();
      expect((ev['kind'], ev['oldMeterKm'], ev['newMeterKm'], ev['reason'], ev['by'], ev['byName']),
          ('set', 15400.0, 15000.0, 'odometer photo', 'uA', 'Admin'));
      expect(ev['at'], isA<Timestamp>());
      final next = applyTraccarTotal(VehicleMeter.fromMap(d), 15410)!;
      expect(next.meterKm, 15010);
    });

    test('raise only goes up', () async {
      final db = FakeFirebaseFirestore();
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').set({'vehicleNumber': 'WP-1111', 'meterKm': 15400.0, 'km': 15400.0});
      expect(
        () => writeManualVehicleMeter(
            db: db, vehicleNumber: 'WP-1111', newMeterKm: 15000, reason: 'svc', kind: 'raise', uid: 'u', userName: 'T'),
        throwsA(isA<StateError>()),
      );
    });

    Future<void> pumpOffer(WidgetTester tester, FakeFirebaseFirestore db, double doneKm) async {
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => offerRaiseVehicleMeter(ctx,
                  db: db, vehicleNumber: 'WP-1111', doneKm: doneKm, recordNo: 'SVC-0009', currentUidOverride: 'uT'),
              child: const Text('GO'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('GO'));
      await tester.pumpAndSettle();
    }

    testWidgets('service form: done km above the meter offers a raise (audit event)', (tester) async {
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('uT').set({'name': 'Tech', 'role': 'technical', 'repairPermissions': ['SERVICE_DO']});
      final ref = db.collection(kVehicleKmCacheCollection).doc('WP-1111');
      await ref.set({'vehicleNumber': 'WP-1111', 'meterKm': 15000.0, 'km': 15000.0, 'traccarTotalKm': 15000.0, 'offsetKm': 0.0});
      await pumpOffer(tester, db, 14900);
      expect(find.byKey(const ValueKey('meter-raise-dialog')), findsNothing);
      await pumpOffer(tester, db, 15200);
      expect(find.byKey(const ValueKey('meter-raise-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('meter-raise-yes')));
      await tester.pumpAndSettle();
      final d = (await ref.get()).data()!;
      expect((d['meterKm'], d['offsetKm']), (15200.0, 200.0));
      final ev = (await ref.collection('events').get()).docs.single.data();
      expect((ev['kind'], ev['oldMeterKm'], ev['newMeterKm']), ('raise', 15000.0, 15200.0));
      expect(ev['reason'], contains('SVC-0009'));
    });
  });

  group('cluster', () {
    final now = DateTime(2026, 12, 4, 10);
    Map<String, dynamic> pos({double totalKm = 15300, double knots = 27, bool? ignition = true, Duration age = const Duration(minutes: 1)}) => {
          'deviceId': 7,
          'speed': knots,
          'fixTime': now.subtract(age).toUtc().toIso8601String(),
          'attributes': {'totalDistance': totalKm * 1000, 'ignition': ?ignition},
        };

    Future<FakeFirebaseFirestore> pump(
      WidgetTester tester, {
      Map<String, dynamic>? meterDoc,
      Future<List<Map<String, dynamic>>> Function()? fetcher,
      Size size = const Size(1200, 900),
      bool reducedMotion = true,
      String role = 'admin',
      FakeFirebaseFirestore? db,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final fdb = db ?? FakeFirebaseFirestore();
      if (db == null) {
        await fdb.collection('users').doc('uA').set({'name': 'Admin', 'role': role});
        if (meterDoc != null) await fdb.collection(kVehicleKmCacheCollection).doc('WP-1111').set(meterDoc);
      }
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: MediaQuery(
          data: MediaQueryData(size: size, disableAnimations: reducedMotion),
          child: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: VehicleMeterCluster(
                vehicleNumber: 'WP-1111',
                traccarDeviceId: 7,
                gpsDeviceId: 'DEV7',
                firestoreOverride: fdb,
                currentUidOverride: 'uA',
                nowOverride: () => now,
                positionsFetcher: fetcher ?? () async => [pos()],
              ),
            ),
          ),
        ),
      ));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      return fdb;
    }

    Future<void> unmount(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
    }

    String digits(WidgetTester tester) => [
          for (var i = 0; i < 7; i++)
            tester
                .widgetList<Text>(find.descendant(
                    of: find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key as ValueKey<String>).value.startsWith('meter-digit-$i-')),
                    matching: find.byType(Text)))
                .last
                .data!,
        ].join();

    Map<String, dynamic> meter(double km, {double offset = 0, double? total, Duration age = const Duration(minutes: 3)}) => {
          'vehicleNumber': 'WP-1111',
          'km': km,
          'meterKm': km,
          'offsetKm': offset,
          'traccarTotalKm': total ?? km - offset,
          'gpsDeviceId': 'DEV7',
          'updatedAt': Timestamp.fromDate(now.subtract(age)),
        };

    testWidgets('display: Firestore ahead of live', (tester) async {
      await pump(tester, meterDoc: meter(15400), fetcher: () async => [pos(totalKm: 15300)]);
      expect(digits(tester), '0015400');
      expect(tester.widget<Text>(find.byKey(const ValueKey('meter-kmh'))).data, '50');
      expect(find.text('MOVING'), findsOneWidget);
      expect(find.text('IGN ON'), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-offline')), findsNothing);
      expect(find.byKey(const ValueKey('meter-set')), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('display: live ahead of Firestore (no Firestore write)', (tester) async {
      final db = await pump(tester, meterDoc: meter(15400), fetcher: () async => [pos(totalKm: 15412.6)]);
      expect(digits(tester), '0015412');
      expect((await db.collection(kVehicleKmCacheCollection).doc('WP-1111').get()).data()!['meterKm'], 15400.0);
      await unmount(tester);
    });

    testWidgets('display: live total below after a reset uses the offset', (tester) async {
      await pump(tester, meterDoc: meter(15400, offset: 15280), fetcher: () async => [pos(totalKm: 125)]);
      expect(digits(tester), '0015405');
      await unmount(tester);
    });

    testWidgets('Traccar unreachable: meter + OFFLINE; stale chip when old', (tester) async {
      await pump(tester,
          meterDoc: meter(15400, age: const Duration(minutes: 40)), fetcher: () async => throw Exception('down'), role: 'technical');
      expect(digits(tester), '0015400');
      expect(find.byKey(const ValueKey('meter-offline')), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-stale')), findsOneWidget);
      expect(find.text('OFFLINE'), findsWidgets);
      expect(tester.widget<Text>(find.byKey(const ValueKey('meter-kmh'))).data, '--');
      expect(find.byKey(const ValueKey('meter-set')), findsNothing); // not admin / owner
      await unmount(tester);
    });

    testWidgets('idle / stopped from ignition when not moving', (tester) async {
      await pump(tester, meterDoc: meter(15400), fetcher: () async => [pos(knots: 0, ignition: true)]);
      expect(find.text('IDLE'), findsOneWidget);
      await unmount(tester);
      await pump(tester, meterDoc: meter(15400), fetcher: () async => [pos(knots: 0, ignition: false)]);
      expect(find.text('STOPPED'), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('digits roll when the meter changes (reduced motion off)', (tester) async {
      final db = await pump(tester, meterDoc: meter(15400), fetcher: () async => [], reducedMotion: false);
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'meterKm': 15401.0, 'km': 15401.0});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // Mid-roll: the old and the new last digit are both on screen.
      expect(find.byKey(const ValueKey('meter-digit-6-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-digit-6-1')), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('meter-digit-6-0')), findsNothing);
      expect(digits(tester), '0015401');
      await unmount(tester);
    });

    testWidgets('reduced motion: no roll', (tester) async {
      final db = await pump(tester, meterDoc: meter(15400), fetcher: () async => []);
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'meterKm': 15401.0, 'km': 15401.0});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('meter-digit-6-0')), findsNothing);
      expect(find.byKey(const ValueKey('meter-digit-6-1')), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('next services: due on the meter, overdue in red, awaiting approval chip', (tester) async {
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('uA').set({'name': 'Admin', 'role': 'admin'});
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').set(meter(4401));
      await db.collection('service_items').doc('s1').set(
          {'name': 'OIL', 'intervalKm': 1700, 'firstKm': 2700, 'warnBeforeKm': 1000, 'active': true, 'appliesTo': 'ALL'});
      await db.collection('service_items').doc('s2').set(
          {'name': 'TYRES', 'intervalKm': 12500, 'warnBeforeKm': 1000, 'active': true, 'appliesTo': 'ALL'});
      await db.collection('service_records').doc('r1').set({
        'vehicleNumber': 'WP-1111',
        'status': 'APPROVED',
        'scheduleId': 's1',
        'milestoneKm': 2700,
        'doneKm': 2900,
        'serviceDate': Timestamp.fromDate(DateTime(2026, 6, 1)),
        'submittedAt': Timestamp.fromDate(DateTime(2026, 6, 1)),
      });
      await db.collection('service_records').doc('r2').set({
        'vehicleNumber': 'WP-1111',
        'status': 'SUBMITTED',
        'scheduleId': 's2',
        'milestoneKm': 12500,
        'doneKm': 4400,
        'serviceDate': Timestamp.fromDate(DateTime(2026, 12, 1)),
        'submittedAt': Timestamp.fromDate(DateTime(2026, 12, 1)),
      });
      await pump(tester, db: db, fetcher: () async => []);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('meter-next-s1')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('meter-next-remaining-s1'))).data, '1 km over');
      expect(find.text('Due 4400 km · last 2900 km'), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-next-awaiting-s2')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('meter-next-remaining-s2'))).data, '8099 km left');
      await unmount(tester);
    });

    testWidgets('set meter dialog: reason required, saves with an audit event', (tester) async {
      final db = await pump(tester, meterDoc: meter(15400), fetcher: () async => []);
      await tester.tap(find.byKey(const ValueKey('meter-set')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('meter-set-km')), '15000');
      await tester.enterText(find.byKey(const ValueKey('meter-set-reason')), 'x');
      await tester.tap(find.byKey(const ValueKey('meter-set-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('meter-set-error')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('meter-set-reason')), 'odometer photo');
      await tester.tap(find.byKey(const ValueKey('meter-set-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('meter-set-dialog')), findsNothing);
      expect(digits(tester), '0015000');
      final ev = await db.collection(kVehicleKmCacheCollection).doc('WP-1111').collection('events').get();
      expect(ev.docs.single.data()['kind'], 'set');
      await unmount(tester);
    });

    for (final size in const [Size(390, 844), Size(768, 1024), Size(1200, 900), Size(390, 360), Size(1200, 300)]) {
      testWidgets('no overflow at ${size.width.toInt()}x${size.height.toInt()}', (tester) async {
        await pump(tester, meterDoc: meter(9999999), size: size);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('meter-cluster')), findsOneWidget);
        await unmount(tester);
      });
    }
  });
}
