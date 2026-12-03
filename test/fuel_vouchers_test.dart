// Fuel Vouchers: consumption maths, derived voucher balance, permissions,
// Colombo ranges, repo (duplicate voucher, overdraw, idempotent fill),
// Record-fill widget (GPS km auto, stale -> manual, double tap), home
// screen (reduced motion, 390 / 1200 px), fuel permission editing.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/fuel_logic.dart';
import 'package:project_200_machine/fuel_screens.dart';
import 'package:project_200_machine/main.dart' show AppTheme, TruckRepairAccessScreen;

final _t0 = DateTime.utc(2026, 11, 1, 4);

FuelFill _f(String id, int day, double km, double litres,
        {bool full = true,
        String voucher = 'V1',
        String truck = 't1',
        double? amount,
        bool stale = false,
        String src = 'gps',
        String status = 'ok'}) =>
    FuelFill(
      id: id,
      voucherId: voucher,
      vehicleId: truck,
      vehicleNumber: truck.toUpperCase(),
      litres: litres,
      amount: amount ?? litres * 300,
      fullTank: full,
      kmAtFill: km,
      kmSource: src,
      kmStale: stale,
      filledAt: _t0.add(Duration(days: day)),
      status: status,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  group('consumption', () {
    test('two full fills with a partial between', () {
      final fills = [
        _f('a', 0, 1000, 50),
        _f('p', 2, 1200, 20, full: false),
        _f('b', 4, 1500, 30),
      ];
      final iv = fuelIntervals(fills).single;
      expect(iv.km, 500);
      expect(iv.litres, 50); // b + partial, excluding a
      expect(iv.kmPerL, 10);
      expect(iv.lPer100km, 10);
      expect(iv.rsPerKm, closeTo(50 * 300 / 500, 1e-9));
      expect(iv.needsCheck, isFalse);
      expect(fillBaselineNote(fills.first, fills), 'first fill');
      expect(fillBaselineNote(fills.last, fills), isNull);
    });

    test('voided fill ignored', () {
      final fills = [
        _f('a', 0, 1000, 50),
        _f('p', 2, 1200, 20, full: false, status: 'void'),
        _f('b', 4, 1500, 30),
      ];
      expect(fuelIntervals(fills).single.litres, 30);
    });

    test('stale / manual / km <= 0 / out of range -> Check (still shown)', () {
      expect(fuelIntervals([_f('a', 0, 1000, 50), _f('b', 1, 1400, 40, stale: true)]).single.checkReasons,
          contains('GPS km stale'));
      expect(fuelIntervals([_f('a', 0, 1000, 50, src: 'manual'), _f('b', 1, 1400, 40)]).single.checkReasons,
          contains('manual km'));
      final zero = fuelIntervals([_f('a', 0, 1000, 50), _f('b', 1, 1000, 40)]).single;
      expect(zero.checkReasons, contains('km not increasing'));
      expect(zero.kmPerL, isNull);
      final odd = fuelIntervals([_f('a', 0, 1000, 50), _f('b', 1, 3000, 40)]).single; // 50 km/L
      expect(odd.checkReasons, contains('km/L out of range'));
    });

    test('first-ever fill has no interval', () {
      expect(fuelIntervals([_f('a', 0, 1000, 50)]), isEmpty);
    });

    test('km continues across vouchers; per-voucher km driven uses the fill before the voucher', () {
      final fills = [
        _f('a', 0, 1000, 50, voucher: 'V1'),
        _f('b', 3, 1400, 40, voucher: 'V1'),
        _f('c', 6, 1800, 40, voucher: 'V2'),
        _f('d', 9, 2300, 50, voucher: 'V2'),
      ];
      final v2 = voucherTruckBreakdown('V2', fills).single;
      expect(v2.kmDriven, 900); // 2300 - 1400 (last fill before V2)
      expect(v2.hasBaselineBeforeVoucher, isTrue);
      expect(v2.fills, 2);
      expect(v2.litres, 90);
      expect(v2.kmPerL, closeTo((400 + 500) / 90, 1e-9)); // intervals ending on V2
      final v1 = voucherTruckBreakdown('V1', fills).single;
      expect(v1.kmDriven, 400);
      expect(v1.hasBaselineBeforeVoucher, isFalse);
    });

    test('truck stats: last 3 average, overall, trend, range totals', () {
      final fills = [
        _f('a', 0, 1000, 50),
        _f('b', 3, 1500, 50), // 10
        _f('c', 6, 2000, 50), // 10
        _f('d', 9, 2500, 50), // 10
        _f('e', 12, 3100, 50), // 12 -> up
      ];
      final s = truckFuelStats(fills, start: _t0.add(const Duration(days: 8)), end: _t0.add(const Duration(days: 20)))
          .single;
      expect(s.litresInRange, 100);
      expect(s.avgKmPerLLast3, closeTo(1600 / 150, 1e-9));
      expect(s.avgKmPerLOverall, closeTo(2100 / 200, 1e-9));
      expect(s.trend, FuelTrend.up);
      expect(s.checkCount, 0);
    });
  });

  group('voucher balance / validation / money', () {
    const v = FuelVoucher(id: 'V1', voucherNo: 'A1', station: 'CPC', totalAmount: 10000);
    test('derived, void excluded, low and exhausted', () {
      final fills = [
        _f('a', 0, 1, 10, amount: 4000),
        _f('b', 1, 2, 10, amount: 5500, truck: 't2'),
        _f('x', 2, 3, 10, amount: 500, status: 'void'),
      ];
      final s = summarizeVoucher(v, fills);
      expect(s.used, 9500);
      expect(s.balance, 500);
      expect(s.trucks, 2);
      expect(s.low, isTrue);
      expect(summarizeVoucher(v, [_f('a', 0, 1, 10, amount: 10000)]).exhausted, isTrue);
    });
    test('overdraw blocked; price/L rounding', () {
      expect(validateFill(litres: 10, amount: 600, voucherBalance: 500), contains('Rs 500.00 left'));
      expect(validateFill(litres: 0, amount: 100, voucherBalance: 500), isNotNull);
      expect(validateFill(litres: 1, amount: 0, voucherBalance: 500), isNotNull);
      expect(validateFill(litres: 1, amount: 500, voucherBalance: 500), isNull);
      expect(pricePerLitre(1000, 3), 333.33);
      expect(pricePerLitre(1000, 0), isNull);
      expect(formatRs(1234567.5), 'Rs 1,234,567.50');
      expect(voucherDocId(' ab-12  x '), 'V_AB_12_X');
    });
  });

  group('permissions', () {
    test('no role defaults: only ticked users; admin / owner always', () {
      for (final role in ['management', 'supervisor', 'driver', 'field_worker', 'technical', 'unloading_site']) {
        expect(effectiveFuelPerms({'role': role}), isEmpty, reason: role);
        // A per-user tick works for any role.
        expect(effectiveFuelPerms({'role': role, 'fuelPermissions': [kPermFuelEnter]}),
            {kPermFuelView, kPermFuelEnter}, reason: role);
      }
      expect(effectiveFuelPerms({'role': 'admin'}), {...kAllFuelPerms});
      expect(effectiveFuelPerms({'role': 'owner', 'fuelPermissions': <String>[]}), {...kAllFuelPerms});
      expect(effectiveFuelPerms({'role': 'supervisor', 'fuelPermissions': <String>[]}), isEmpty);
      expect(effectiveFuelPerms({'role': 'supervisor', 'fuelPermissions': ['X', kPermFuelView]}), {kPermFuelView});
      expect(hasFuelPerm({'role': 'supervisor', 'fuelPermissions': [kPermFuelManage]}, kPermFuelView), isTrue);
      expect(canVoidFuel({'role': 'management', 'fuelPermissions': kAllFuelPerms}), isFalse);
      expect(canVoidFuel({'role': 'owner'}), isTrue);
    });

    test('dependency: ENTER / MANAGE tick + lock VIEW; untick VIEW cascades', () {
      var p = toggleFuelPerm(<String>{}, kPermFuelEnter, true);
      expect(p, {kPermFuelView, kPermFuelEnter});
      expect(fuelViewLocked(p), isTrue);
      p = toggleFuelPerm(p, kPermFuelManage, true);
      expect(p, {...kAllFuelPerms});
      p = toggleFuelPerm(p, kPermFuelEnter, false);
      expect(p, {kPermFuelView, kPermFuelManage});
      p = toggleFuelPerm(p, kPermFuelView, false);
      expect(p, isEmpty);
      expect(fuelViewLocked(toggleFuelPerm(<String>{}, kPermFuelView, true)), isFalse);
      expect(describeFuelPerms({kPermFuelView, kPermFuelEnter}), 'View fuel, Record fuel fills');
      expect(describeFuelPerms({}), 'none');
    });
    test('Colombo month ranges', () {
      final now = DateTime.utc(2026, 11, 30, 19); // 2026-12-01 00:30 in Colombo
      final r = colomboMonthRange(now);
      expect(r.start, DateTime.utc(2026, 11, 30, 18, 30));
      expect(r.end, DateTime.utc(2026, 12, 31, 18, 30));
      expect(colomboMonthRange(now, offset: -1).start, DateTime.utc(2026, 10, 31, 18, 30));
      expect(colomboYmdHm(now), '2026-12-01 00:30');
    });
    test('GPS km stale rules', () {
      final now = DateTime(2026, 12, 1, 10);
      expect(isGpsKmStale(GpsKmReading(5000, now.subtract(const Duration(minutes: 5))), now: now), isFalse);
      expect(isGpsKmStale(GpsKmReading(5000, now.subtract(const Duration(minutes: 20))), now: now), isTrue);
      expect(isGpsKmStale(const GpsKmReading(5000, null), now: now), isTrue);
      expect(
          isGpsKmStale(GpsKmReading(5000, now), now: now, previousFillKm: 5000), isTrue); // frozen
    });
  });

  Future<FakeFirebaseFirestore> fixture({double total = 10000}) async {
    final db = FakeFirebaseFirestore();
    await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
    await db.collection('users').doc('uidSup').set({
      'name': 'Sup Sam',
      'role': 'supervisor',
      'fuelPermissions': [kPermFuelView, kPermFuelEnter],
    });
    await db.collection('users').doc('uidMgmt').set({'name': 'Mia', 'role': 'management'});
    await db.collection('users').doc('uidView').set({'name': 'Vic', 'role': 'technical', 'fuelPermissions': [kPermFuelView]});
    await db.collection('users').doc('uidMan').set({'name': 'Max', 'role': 'management', 'fuelPermissions': [kPermFuelManage]});
    await db.collection('users').doc('uidDrv').set({'name': 'Dan', 'role': 'driver'});
    await db.collection('trucks').doc('t1').set({'truckNumber': 'WP-1111', 'gpsDeviceId': '9', 'isCompanyTruck': true});
    await db.collection('trucks').doc('t2').set({'truckNumber': 'PV-2222'});
    await FuelRepo(db).createVoucher(
      voucherNo: 'CPC-001',
      station: 'Ceypetco Kandy',
      totalAmount: total,
      issuedDate: DateTime.utc(2026, 11, 1),
      uid: 'uidAdmin',
      name: 'Admin',
    );
    return db;
  }

  group('repo', () {
    test('duplicate voucher no. blocked (case / spaces)', () async {
      final db = await fixture();
      await expectLater(
        FuelRepo(db).createVoucher(
            voucherNo: ' cpc-001 ', station: 'X', totalAmount: 1, issuedDate: DateTime.utc(2026), uid: 'u', name: 'n'),
        throwsA(isA<FuelDuplicateVoucherException>()),
      );
    });

    test('overdraw blocked; same client id saves once', () async {
      final db = await fixture(total: 1000);
      final repo = FuelRepo(db);
      final v = (await repo.activeVouchers()).single;
      final truck = (await db.collection('trucks').doc('t1').get()).data()!;
      Future<bool> save(String id, double amount) => repo.recordFill(
            fillId: id,
            voucher: v,
            truck: truck,
            vehicleId: 't1',
            litres: 2,
            amount: amount,
            fullTank: true,
            kmAtFill: 1000,
            kmSource: 'gps',
            kmStale: false,
            filledAt: DateTime.utc(2026, 11, 2),
            uid: 'uidSup',
            name: 'Sup Sam',
          );
      await expectLater(save('f1', 1500), throwsA(isA<StateError>()));
      expect(await save('f1', 600), isTrue);
      expect(await save('f1', 600), isFalse);
      final fills = await repo.fillsForVoucher(v.id);
      expect(fills.length, 1);
      expect(fills.single.pricePerLitre, 300);
      await expectLater(save('f2', 401), throwsA(isA<StateError>())); // 400 left
    });
  });

  group('widgets', () {
    Future<void> settle(WidgetTester tester, [int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    void surface(WidgetTester tester, Size size) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }

    final now = DateTime(2026, 11, 20, 10);

    Future<void> pumpRecord(WidgetTester tester, FirebaseFirestore db, GpsKmReading? gps,
        {Size size = const Size(390, 844)}) async {
      surface(tester, size);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: ElevatedButton(
                key: const ValueKey('open'),
                onPressed: () => Navigator.of(ctx).push(MaterialPageRoute(
                  builder: (_) => RecordFuelFillScreen(
                    firestoreOverride: db,
                    currentUidOverride: 'uidSup',
                    gpsKmOverride: (_) async => gps,
                    nowOverride: () => now,
                  ),
                )),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('open')));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('fuel-fill-truck')));
      await settle(tester, 4);
      await tester.tap(find.byKey(const ValueKey('fuel-truck-WP-1111')));
      await settle(tester, 4);
    }

    for (final size in [const Size(390, 844), const Size(1200, 900)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('record fill: GPS km auto-captured, double tap saves once ($label)', (tester) async {
        final db = await fixture();
        await pumpRecord(tester, db, GpsKmReading(15234.6, now.subtract(const Duration(minutes: 2))), size: size);
        expect(find.byKey(const ValueKey('fuel-fill-gps-notice')), findsNothing);
        expect(find.textContaining('Last fill: none (first fill)'), findsOneWidget);
        await tester.enterText(find.byKey(const ValueKey('fuel-fill-litres')), '40');
        await tester.enterText(find.byKey(const ValueKey('fuel-fill-amount')), '9000');
        await tester.pump();
        expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-fill-ppl'))).data, 'Price/L: 225.00');
        final save = find.byKey(const ValueKey('fuel-fill-save'));
        await tester.ensureVisible(save);
        await tester.tap(save);
        await tester.tap(save, warnIfMissed: false);
        await settle(tester, 12);
        expect(tester.takeException(), isNull);
        final fills = (await db.collection('fuel_fills').get()).docs;
        expect(fills.length, 1);
        final d = fills.single.data();
        expect(d['kmAtFill'], 15234.6);
        expect(d['kmSource'], 'gps');
        expect(d['kmStale'], isFalse);
        expect(d['amount'], 9000);
        expect(d['pricePerLitre'], 225);
        expect(d['vehicleNumber'], 'WP-1111');
        expect(d['enteredByName'], 'Sup Sam');
        expect(find.byKey(const ValueKey('open')), findsOneWidget); // popped after success
      });
    }

    testWidgets('record fill: stale GPS -> notice + manual km saved as manual', (tester) async {
      final db = await fixture();
      await pumpRecord(tester, db, GpsKmReading(15000, now.subtract(const Duration(hours: 3))));
      expect(find.byKey(const ValueKey('fuel-fill-gps-notice')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-manual-km')), '15321');
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-litres')), '10');
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-amount')), '3000');
      final save = find.byKey(const ValueKey('fuel-fill-save'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await settle(tester, 12);
      final d = (await db.collection('fuel_fills').get()).docs.single.data();
      expect(d['kmAtFill'], 15321);
      expect(d['kmSource'], 'manual');
      expect(d['kmStale'], isFalse);
    });

    testWidgets('record fill: overdraw shows the remaining balance', (tester) async {
      final db = await fixture(total: 1000);
      await pumpRecord(tester, db, GpsKmReading(15000, now));
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-litres')), '10');
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-amount')), '2000');
      final save = find.byKey(const ValueKey('fuel-fill-save'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await settle(tester, 4);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-fill-error'))).data,
          contains('Rs 1,000.00 left'));
      expect((await db.collection('fuel_fills').get()).docs, isEmpty);
    });

    Future<FakeFirebaseFirestore> withFills() async {
      final db = await fixture(total: 50000);
      final vid = voucherDocId('CPC-001');
      Future<void> fill(String id, int day, double km, double litres, {bool stale = false}) =>
          db.collection('fuel_fills').doc(id).set({
            'voucherId': vid,
            'voucherNo': 'CPC-001',
            'vehicleId': 't1',
            'vehicleNumber': 'WP-1111',
            'litres': litres,
            'amount': litres * 300,
            'pricePerLitre': 300,
            'fullTank': true,
            'kmAtFill': km,
            'kmSource': 'gps',
            'kmStale': stale,
            'filledAt': Timestamp.fromDate(DateTime.utc(2026, 11, day, 4)),
            'status': 'ok',
          });
      await fill('a', 3, 1000, 50);
      await fill('b', 8, 1500, 50);
      await fill('c', 14, 2000, 50, stale: true);
      return db;
    }

    for (final size in [const Size(390, 844), const Size(1200, 900)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('home: voucher card, tabs, Check chip, permissions ($label)', (tester) async {
        surface(tester, size);
        final db = await withFills();
        await tester.pumpWidget(MaterialApp(
          theme: AppTheme.light(),
          home: FuelVouchersScreen(firestoreOverride: db, currentUidOverride: 'uidSup', nowOverride: () => now),
        ));
        await settle(tester, 12);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('fuel-record-fill')), findsOneWidget); // ENTER
        expect(find.byKey(const ValueKey('fuel-new-voucher')), findsNothing); // no MANAGE
        final bal = find.descendant(
            of: find.byKey(ValueKey('fuel-voucher-balance-${voucherDocId('CPC-001')}')), matching: find.byType(Text));
        expect(tester.widget<Text>(bal).data, 'Rs 5,000.00'); // 50,000 - 3 x 15,000
        await tester.tap(find.text('Trucks'));
        await settle(tester, 6);
        expect(find.byKey(const ValueKey('fuel-trucks-table')), findsOneWidget);
        expect(find.byKey(const ValueKey('fuel-check-chip')), findsWidgets);
        await tester.tap(find.text('Fills'));
        await settle(tester, 6);
        expect(find.byKey(const ValueKey('fuel-fills-table')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('reduced motion: values final on the first frame; with motion they count up', (tester) async {
      surface(tester, const Size(390, 844));
      Widget app({required bool reduce}) => MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(disableAnimations: reduce),
              child: const Scaffold(
                body: Column(children: [
                  FuelCountUp(value: 5000, format: formatRs, key: ValueKey('cu')),
                  FuelBalanceBar(ratio: 0.5, color: Colors.green),
                ]),
              ),
            ),
          );
      Text cu() => tester.widget<Text>(find.descendant(of: find.byKey(const ValueKey('cu')), matching: find.byType(Text)));
      double bar() => tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value!;

      await tester.pumpWidget(app(reduce: true));
      expect(cu().data, 'Rs 5,000.00');
      expect(bar(), 0.5);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(reduce: false));
      expect(cu().data, 'Rs 0.00');
      await tester.pump(const Duration(milliseconds: 400));
      expect(cu().data, 'Rs 5,000.00');
      expect(bar(), 0.5);
    });

    testWidgets('driver: no access; admin: can create voucher', (tester) async {
      surface(tester, const Size(1200, 900));
      final db = await fixture();
      await tester.pumpWidget(MaterialApp(
        home: FuelVouchersScreen(firestoreOverride: db, currentUidOverride: 'uidDrv', nowOverride: () => now),
      ));
      await settle(tester, 6);
      expect(find.byKey(const ValueKey('fuel-no-access')), findsOneWidget);

      await tester.pumpWidget(MaterialApp(
        key: UniqueKey(),
        home: FuelVouchersScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin', nowOverride: () => now),
      ));
      await settle(tester, 8);
      await tester.tap(find.byKey(const ValueKey('fuel-new-voucher')));
      await settle(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('fuel-voucher-no')), 'cpc-001');
      await tester.enterText(find.byKey(const ValueKey('fuel-voucher-station')), 'X');
      await tester.enterText(find.byKey(const ValueKey('fuel-voucher-total')), '5000');
      await tester.tap(find.byKey(const ValueKey('fuel-voucher-save')));
      await settle(tester, 4);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-voucher-error'))).data,
          contains('already exists'));
      await tester.enterText(find.byKey(const ValueKey('fuel-voucher-no')), 'CPC-002');
      await tester.tap(find.byKey(const ValueKey('fuel-voucher-save')));
      await settle(tester, 8);
      expect((await db.collection('fuel_vouchers').get()).docs.length, 2);
    });

    testWidgets('buttons per permission: VIEW only / ENTER / MANAGE / none', (tester) async {
      surface(tester, const Size(1200, 900));
      final db = await fixture();
      Future<void> open(String uid) async {
        await tester.pumpWidget(MaterialApp(
          key: UniqueKey(),
          home: FuelVouchersScreen(firestoreOverride: db, currentUidOverride: uid, nowOverride: () => now),
        ));
        await settle(tester, 8);
      }

      await open('uidView'); // technical + VIEW
      expect(find.byKey(const ValueKey('fuel-no-access')), findsNothing);
      expect(find.byKey(const ValueKey('fuel-record-fill')), findsNothing);
      expect(find.byKey(const ValueKey('fuel-new-voucher')), findsNothing);

      await open('uidSup'); // VIEW + ENTER
      expect(find.byKey(const ValueKey('fuel-record-fill')), findsOneWidget);
      expect(find.byKey(const ValueKey('fuel-new-voucher')), findsNothing);

      await open('uidMan'); // MANAGE (VIEW implied), no ENTER
      expect(find.byKey(const ValueKey('fuel-record-fill')), findsNothing);
      expect(find.byKey(const ValueKey('fuel-new-voucher')), findsOneWidget);

      await open('uidMgmt'); // management, nothing ticked
      expect(find.byKey(const ValueKey('fuel-no-access')), findsOneWidget);
    });

    testWidgets('voucher menu: MANAGE can close, only admin / owner can void', (tester) async {
      surface(tester, const Size(1200, 900));
      final db = await fixture();
      Future<void> open(String uid) async {
        await tester.pumpWidget(MaterialApp(
          key: UniqueKey(),
          home: FuelVoucherDetailScreen(
              voucherId: voucherDocId('CPC-001'), firestoreOverride: db, currentUidOverride: uid, nowOverride: () => now),
        ));
        await settle(tester, 8);
      }

      await open('uidMan');
      await tester.tap(find.byKey(const ValueKey('fuel-voucher-menu')));
      await settle(tester, 3);
      expect(find.byKey(const ValueKey('fuel-voucher-close')), findsOneWidget);
      expect(find.byKey(const ValueKey('fuel-voucher-void')), findsNothing);

      await open('uidAdmin');
      await tester.tap(find.byKey(const ValueKey('fuel-voucher-menu')));
      await settle(tester, 3);
      expect(find.byKey(const ValueKey('fuel-voucher-void')), findsOneWidget);

      await open('uidSup');
      expect(find.byKey(const ValueKey('fuel-voucher-menu')), findsNothing);
    });

    for (final size in [const Size(390, 844), const Size(1200, 900)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('access screen Fuel group: tick, lock, cascade, save + audit ($label)', (tester) async {
        surface(tester, size);
        final db = await fixture();
        await db.collection('users').doc('uidTech').set({'name': 'Tom', 'role': 'technical'});
        Future<void> open(Map<String, dynamic> target, {String id = 'uidTech'}) async {
          await tester.pumpWidget(MaterialApp(
            key: UniqueKey(),
            theme: AppTheme.light(),
            home: TruckRepairAccessScreen(
              userId: id,
              userName: 'Tom',
              initialPermissions: const {},
              firestoreOverride: db,
              currentUidOverride: 'uidAdmin',
              targetUserData: target,
            ),
          ));
          await settle(tester, 3);
        }

        CheckboxListTile box(String k) => tester.widget<CheckboxListTile>(find.byKey(ValueKey('fuel-perm-$k')));
        Future<void> tap(String k) async {
          final f = find.byKey(ValueKey('fuel-perm-$k'));
          await tester.ensureVisible(f);
          await tester.tap(f);
          await tester.pump();
        }

        await open({'role': 'technical'});
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('fuel-perm-group')), findsOneWidget);
        expect(find.text('View fuel'), findsOneWidget);
        expect(find.text('Record fuel fills'), findsOneWidget);
        expect(find.text('Add / manage vouchers'), findsOneWidget);
        for (final k in kAllFuelPerms) {
          expect(box(k).value, isFalse, reason: k);
        }

        // Nothing changed -> nothing written.
        final save = find.text('SAVE');
        await tester.ensureVisible(save);
        await tester.tap(save);
        await settle(tester, 4);
        var doc = (await db.collection('users').doc('uidTech').get()).data()!;
        expect(doc.containsKey('fuelPermissions'), isFalse);
        expect((await db.collection('users').doc('uidTech').collection('events').get()).docs, isEmpty);

        await open({'role': 'technical'});
        await tap(kPermFuelEnter);
        expect(box(kPermFuelView).value, isTrue);
        expect(box(kPermFuelView).onChanged, isNull); // locked
        await tap(kPermFuelManage);
        await tap(kPermFuelEnter);
        expect(box(kPermFuelView).onChanged, isNull); // still locked by MANAGE
        await tester.ensureVisible(save);
        await tester.tap(save);
        await settle(tester, 4);
        doc = (await db.collection('users').doc('uidTech').get()).data()!;
        expect(doc['fuelPermissions'], [kPermFuelView, kPermFuelManage]);
        expect(doc['fuelPermissionsUpdatedByUid'], 'uidAdmin');
        expect(doc['fuelPermissionsUpdatedByName'], 'Admin');
        final events = (await db.collection('users').doc('uidTech').collection('events').get()).docs;
        expect(events.single['action'], 'FUEL_PERMISSIONS_CHANGED');
        expect(events.single['actorUid'], 'uidAdmin');
        expect(events.single['summary'], 'Fuel access: none -> View fuel, Add / manage vouchers');

        // Untick VIEW -> everything off.
        await open({'role': 'technical', 'fuelPermissions': [kPermFuelView]});
        await tap(kPermFuelView);
        for (final k in kAllFuelPerms) {
          expect(box(k).value, isFalse, reason: k);
        }
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('access screen: admin / owner target shows all ticked + locked', (tester) async {
      surface(tester, const Size(390, 844));
      final db = await fixture();
      await tester.pumpWidget(MaterialApp(
        home: TruckRepairAccessScreen(
          userId: 'uidAdmin',
          userName: 'Admin',
          initialPermissions: const {},
          firestoreOverride: db,
          targetUserData: const {'role': 'owner'},
        ),
      ));
      await settle(tester, 3);
      expect(find.byKey(const ValueKey('fuel-perm-admin-note')), findsOneWidget);
      for (final k in kAllFuelPerms) {
        final b = tester.widget<CheckboxListTile>(find.byKey(ValueKey('fuel-perm-$k')));
        expect(b.value, isTrue);
        expect(b.onChanged, isNull);
      }
    });
  });
}
