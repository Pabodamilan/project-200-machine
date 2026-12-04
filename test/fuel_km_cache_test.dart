// Fuel km from Firestore only (vehicle_km_cache): reader / stale rule /
// no-cache case, live "Km since last fill" via a single-doc listener, fill
// kmAtFill from the cache, no Traccar call from fuel screens, and the
// throttled TraccarKmCacheWriter (>= 1 km or > 10 min, never decreases,
// one write per truck per 5 min per client, one batch).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/fuel_logic.dart';
import 'package:project_200_machine/fuel_screens.dart';
import 'package:project_200_machine/main.dart'
    show AppTheme, FuelEntryScreen, TraccarKmCacheWriter, TraccarService, VehicleKmCache, kVehicleKmCacheCollection;

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  var traccarCalls = 0;
  setUp(() {
    traccarCalls = 0;
    VehicleKmCache.reset();
    TraccarKmCacheWriter.reset();
    TraccarService.fetchPositionsOverride = () async {
      traccarCalls++;
      return [];
    };
    VehicleKmCache.devicesFetcherOverride = () async {
      traccarCalls++;
      return [];
    };
  });
  tearDown(() {
    TraccarService.fetchPositionsOverride = null;
    VehicleKmCache.devicesFetcherOverride = null;
  });

  group('reader (pure)', () {
    final now = DateTime(2026, 12, 2, 10);
    test('doc -> reading; lat / lng / speed only when stored; stale after 15 min', () {
      final r = truckKmFromCacheDoc({'km': 15000.5, 'updatedAt': Timestamp.fromDate(now.subtract(const Duration(minutes: 3)))})!;
      expect(r.km, 15000.5);
      expect(r.lastLat, isNull);
      expect(r.lastLng, isNull);
      expect(r.speedKmh, isNull);
      expect(r.isStale(now), isFalse);
      expect(r.isStale(now.add(const Duration(minutes: 13))), isTrue);
      final withPos = truckKmFromCacheDoc({'km': 1, 'lastLat': 7.1, 'lastLng': 80.1, 'speed': 12})!;
      expect((withPos.lastLat, withPos.lastLng, withPos.speedKmh), (7.1, 80.1, 12.0));
      expect(withPos.isStale(now), isTrue); // no updatedAt
      expect(truckKmFromCacheDoc(null), isNull);
      expect(truckKmFromCacheDoc({'km': 0}), isNull);
      expect(truckKmFromCacheDoc({'vehicleNumber': 'X'}), isNull);
      expect(kmUpdatedAgoText(now.subtract(const Duration(minutes: 3)), now), 'updated 3 min ago');
      expect(kmUpdatedAgoText(now.subtract(const Duration(seconds: 20)), now), 'updated just now');
      expect(kmUpdatedAgoText(null, now), 'update time unknown');
    });

    test('writer throttle rules', () {
      final now = DateTime(2026, 12, 2, 10);
      bool w(double km, {double? cached, int? cachedMinAgo, int? clientMinAgo}) => shouldWriteKmCache(
            newKm: km,
            cachedKm: cached,
            cachedAt: cachedMinAgo == null ? null : now.subtract(Duration(minutes: cachedMinAgo)),
            lastClientWriteAt: clientMinAgo == null ? null : now.subtract(Duration(minutes: clientMinAgo)),
            now: now,
          );
      expect(w(1000), isTrue); // nothing cached
      expect(w(1000.5, cached: 1000, cachedMinAgo: 2), isFalse); // < 1 km and < 10 min
      expect(w(1001, cached: 1000, cachedMinAgo: 2), isTrue); // >= 1 km
      expect(w(1000.2, cached: 1000, cachedMinAgo: 11), isTrue); // stale -> refresh
      expect(w(999, cached: 1000, cachedMinAgo: 60), isFalse); // never decreases
      expect(w(1050, cached: 1000, cachedMinAgo: 60, clientMinAgo: 2), isFalse); // 1 write / 5 min
      expect(w(1050, cached: 1000, cachedMinAgo: 60, clientMinAgo: 6), isTrue);
      expect(w(0), isFalse);
    });
  });

  group('TraccarKmCacheWriter (fake Firestore)', () {
    Future<Map<String, dynamic>?> doc(FirebaseFirestore db, String id) async =>
        (await db.collection(kVehicleKmCacheCollection).doc(id).get()).data();

    test('one transaction; meter >= 0.5 km writes, small change skipped, never decreases, 5-min per-truck throttle',
        () async {
      final db = FakeFirebaseFirestore();
      final t0 = DateTime.now();
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').set({
        'vehicleNumber': 'WP-1111',
        'km': 1000.0,
        'updatedAt': Timestamp.fromDate(t0.subtract(const Duration(minutes: 2))),
      });
      await db.collection(kVehicleKmCacheCollection).doc('WP-2222').set({
        'vehicleNumber': 'WP-2222',
        'km': 500.0,
        'updatedAt': Timestamp.fromDate(t0.subtract(const Duration(minutes: 2))),
      });

      var n = await TraccarKmCacheWriter.write({
        'WP-1111': (km: 1000.4, gpsDeviceId: '9'), // < 0.5 km, fresh -> skip
        'WP-2222': (km: 480.0, gpsDeviceId: '8'), // total dropped -> meter kept, offset written
        'WP-3333': (km: 42.0, gpsDeviceId: '7'), // no cache -> write
      }, db: db, uid: 'u1', now: t0);
      expect(n, 2);
      expect((await doc(db, 'WP-1111'))!['km'], 1000.0);
      final w2 = (await doc(db, 'WP-2222'))!;
      expect(w2['km'], 500.0);
      expect(w2['meterKm'], 500.0);
      expect(w2['offsetKm'], 20.0);
      expect(w2['traccarTotalKm'], 480.0);
      final w3 = (await doc(db, 'WP-3333'))!;
      expect(w3['km'], 42.0);
      expect(w3['source'], 'traccar');
      expect(w3['gpsDeviceId'], '7');
      expect(w3['updatedBy'], 'u1');
      expect(w3['updatedAt'], isA<Timestamp>());

      n = await TraccarKmCacheWriter.write({'WP-1111': (km: 1002.0, gpsDeviceId: '9')}, db: db, uid: 'u1', now: t0);
      expect(n, 1);
      expect((await doc(db, 'WP-1111'))!['km'], 1002.0);
      // Same truck again within 5 min: throttled even though it grew.
      n = await TraccarKmCacheWriter.write({'WP-1111': (km: 1010.0, gpsDeviceId: '9')},
          db: db, uid: 'u1', now: t0.add(const Duration(minutes: 2)));
      expect(n, 0);
      // After 5 min it writes; a lower value later is never written.
      n = await TraccarKmCacheWriter.write({'WP-1111': (km: 1010.0, gpsDeviceId: '9')},
          db: db, uid: 'u1', now: t0.add(const Duration(minutes: 6)));
      expect(n, 1);
      // A lower total later never lowers the meter (only the offset moves).
      n = await TraccarKmCacheWriter.write({'WP-1111': (km: 1005.0, gpsDeviceId: '9')},
          db: db, uid: 'u1', now: t0.add(const Duration(minutes: 20)));
      expect((await doc(db, 'WP-1111'))!['km'], 1010.0);
      expect((await doc(db, 'WP-1111'))!['offsetKm'], 5.0);
      expect(TraccarKmCacheWriter.failures.value, 0);
      expect(traccarCalls, 0);
    });
  });

  Future<FakeFirebaseFirestore> fixture({double? cacheKm, Duration age = const Duration(minutes: 3)}) async {
    final db = FakeFirebaseFirestore();
    await db.collection('users').doc('uidSup').set({
      'name': 'Sup Sam',
      'role': 'supervisor',
      'fuelPermissions': [kPermFuelView, kPermFuelEnter],
    });
    await db.collection('trucks').doc('t1').set({'truckNumber': 'WP-1111', 'gpsDeviceId': '9', 'isCompanyTruck': true});
    await db.collection('fuel_stations').doc('st1').set({'name': 'CPC'});
    await FuelRepo(db).createVoucher(
        voucherNo: 'CPC-001', station: 'Kandy', totalAmount: 50000, issuedDate: DateTime.utc(2026, 11, 1), uid: 'uidSup', name: 'Sup Sam');
    // Previous full fill at 15000 km.
    await db.collection('fuel_fills').doc('prev').set({
      'voucherId': voucherDocId('CPC-001'),
      'vehicleId': 't1',
      'vehicleNumber': 'WP-1111',
      'litres': 40,
      'amount': 12000,
      'fullTank': true,
      'kmAtFill': 15000,
      'kmSource': 'gps',
      'kmStale': false,
      'filledAt': Timestamp.fromDate(DateTime.now().subtract(const Duration(days: 3))),
      'status': 'ok',
    });
    if (cacheKm != null) {
      await db.collection(kVehicleKmCacheCollection).doc('WP-1111').set({
        'vehicleNumber': 'WP-1111',
        'km': cacheKm,
        'updatedAt': Timestamp.fromDate(DateTime.now().subtract(age)),
      });
    }
    return db;
  }

  Future<void> settle(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openRecordFill(WidgetTester tester, FirebaseFirestore db) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: ElevatedButton(
              key: const ValueKey('open'),
              onPressed: () => Navigator.of(ctx).push(MaterialPageRoute(
                builder: (_) => RecordFuelFillScreen(firestoreOverride: db, currentUidOverride: 'uidSup'),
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
    await tester.pump(); // no spinner wait: km arrives from the Firestore listener
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await settle(tester, 4);
  }

  String gpsText(WidgetTester tester, String key) => tester.widget<Text>(find.byKey(ValueKey(key))).data!;

  testWidgets('Record fill: km from Firestore, live "km since last fill", kmAtFill saved, no Traccar', (tester) async {
    final db = await fixture(cacheKm: 15300);
    await openRecordFill(tester, db);
    expect(gpsText(tester, 'fuel-fill-gps'), 'GPS km now: 15300 km (updated 3 min ago) · Km since last fill: 300 km');
    expect(find.byKey(const ValueKey('fuel-fill-gps-notice')), findsNothing);

    // Cache doc changes while the screen is open -> number updates itself.
    await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({
      'km': 15400.0,
      'updatedAt': Timestamp.fromDate(DateTime.now()),
    });
    await settle(tester, 2);
    expect(gpsText(tester, 'fuel-fill-gps'), 'GPS km now: 15400 km (updated just now) · Km since last fill: 400 km');

    await tester.enterText(find.byKey(const ValueKey('fuel-fill-litres')), '40');
    await tester.enterText(find.byKey(const ValueKey('fuel-fill-amount')), '12000');
    final save = find.byKey(const ValueKey('fuel-fill-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await settle(tester, 12);
    final fill = (await db.collection('fuel_fills').where('vehicleId', isEqualTo: 't1').get())
        .docs
        .firstWhere((d) => d.id != 'prev')
        .data();
    expect(fill['kmAtFill'], 15400.0);
    expect(fill['kmSource'], 'gps');
    expect(fill['kmStale'], isFalse);
    expect(traccarCalls, 0);
  });

  testWidgets('Record fill: cache older than 15 min -> stale notice; saved kmStale = true', (tester) async {
    final db = await fixture(cacheKm: 15300, age: const Duration(minutes: 40));
    await openRecordFill(tester, db);
    expect(gpsText(tester, 'fuel-fill-gps'), contains('(updated 40 min ago)'));
    expect(find.byKey(const ValueKey('fuel-fill-gps-notice')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('fuel-fill-litres')), '10');
    await tester.enterText(find.byKey(const ValueKey('fuel-fill-amount')), '3000');
    final save = find.byKey(const ValueKey('fuel-fill-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await settle(tester, 12);
    final fill = (await db.collection('fuel_fills').where('vehicleId', isEqualTo: 't1').get())
        .docs
        .firstWhere((d) => d.id != 'prev')
        .data();
    expect(fill['kmAtFill'], 15300.0);
    expect(fill['kmStale'], isTrue);
    expect(traccarCalls, 0);
  });

  testWidgets('Record fill: no cached km -> "No km yet" + manual km', (tester) async {
    final db = await fixture();
    await openRecordFill(tester, db);
    expect(find.byKey(const ValueKey('fuel-fill-gps')), findsNothing);
    expect(find.textContaining('No km yet for this truck'), findsOneWidget);
    expect(find.byKey(const ValueKey('fuel-fill-manual-km')), findsOneWidget);
    expect(traccarCalls, 0);
  });

  testWidgets('old Fuel Entry voucher section: km from Firestore, live update, no Traccar', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = await fixture(cacheKm: 15100);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: FuelEntryScreen(supervisorName: 'Sup Sam', firestoreOverride: db, currentUidOverride: 'uidSup', billPhotoOverride: _png),
    ));
    await settle(tester);
    final chip = find.byKey(ValueKey('fuel-entry-voucher-${voucherDocId('CPC-001')}'));
    // Single active voucher -> already selected.
    expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
    final pick = find.byKey(const ValueKey('fuel-entry-truck-pick'));
    await tester.ensureVisible(pick);
    await tester.tap(pick);
    await settle(tester, 4);
    await tester.tap(find.byKey(const ValueKey('fuel-truck-WP-1111')));
    await settle(tester, 4);
    expect(gpsText(tester, 'fuel-entry-gps'), 'GPS km now: 15100 km (updated 3 min ago) · Km since last fill: 100 km');
    await db.collection(kVehicleKmCacheCollection).doc('WP-1111').update({'km': 15250.0});
    await settle(tester, 2);
    expect(gpsText(tester, 'fuel-entry-gps'), contains('Km since last fill: 250 km'));
    expect(traccarCalls, 0);
  });
}
