// Garage compact density: target heights (hero, strip default, cards,
// detail cluster / quick actions / tabs), tap targets >= 40 px, the hero
// collapsing on scroll, and the one-constant density flip.
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/app_theme.dart';
import 'package:project_200_machine/garage_ui.dart';
import 'package:project_200_machine/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(() {
    UserDirectory.reset();
    VehicleKmCache.reset();
    TraccarService.fetchPositionsOverride = null;
  });

  test('compact is the default density', () {
    expect(kGarageDensity, GarageDensity.compact);
    expect(GarageDims.of(kGarageDensity).heroPhone, lessThanOrEqualTo(140));
  });

  Future<void> host(WidgetTester t, Widget w, Size size, {double textScale = 1}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true, textScaler: TextScaler.linear(textScale)),
          child: Scaffold(body: w),
        ),
      ),
    ));
  }

  double h(WidgetTester t, String key) => t.getSize(find.byKey(ValueKey(key)).first).height;

  Future<void> pumpGarage(WidgetTester t, Size size, {double textScale = 1}) async {
    final db = FakeFirebaseFirestore();
    for (var i = 1; i <= 30; i++) {
      await db.collection('trucks').doc('t$i').set({'truckNumber': 'WP-${1000 + i}', 'isCompanyTruck': true, 'gpsDeviceId': 'D$i'});
      await db.collection(kVehicleKmCacheCollection).doc('WP-${1000 + i}').set({'vehicleNumber': 'WP-${1000 + i}', 'km': 12345.0});
    }
    await host(
      t,
      GarageScreen(
        name: 'x',
        firestoreOverride: db,
        alertsFutureOverride:
            Future.value((qualifies: true, alerts: <ServiceAlert>[], hasPartialData: false, canDoService: true)),
      ),
      size,
      textScale: textScale,
    );
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('phone 390x844: hero <= 150 px, cards <= 76 px, 8 cards fit', (t) async {
    await pumpGarage(t, const Size(390, 844));
    expect(h(t, 'garage-hero'), lessThanOrEqualTo(150));
    expect(h(t, 'garage-card-WP-1001'), lessThanOrEqualTo(76));
    final list = t.getRect(find.byKey(const ValueKey('garage-truck-list')));
    final fully = find
        .byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key as ValueKey<String>).value.startsWith('garage-card-'))
        .evaluate()
        .where((e) {
      final r = t.getRect(find.byWidget(e.widget));
      return r.top >= list.top && r.bottom <= list.bottom;
    }).length;
    expect(fully, greaterThanOrEqualTo(8));
    // History button keeps a 40 px target.
    final hb = t.getSize(find.byTooltip('View History').first);
    expect(hb.height, greaterThanOrEqualTo(40));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('web 1200x900: hero 160-180 px', (t) async {
    await pumpGarage(t, const Size(1200, 900));
    expect(h(t, 'garage-hero'), inInclusiveRange(160, 180));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('strip is the default below 720 px height', (t) async {
    await pumpGarage(t, const Size(390, 700));
    expect(find.byKey(const ValueKey('garage-hero')), findsNothing);
    expect(h(t, 'garage-hero-strip'), lessThanOrEqualTo(64));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('hero collapses to the strip on scroll and comes back at the top', (t) async {
    await pumpGarage(t, const Size(390, 844));
    expect(find.byKey(const ValueKey('garage-hero')), findsOneWidget);
    await t.drag(find.byKey(const ValueKey('garage-truck-list')), const Offset(0, -300));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('garage-hero-strip')), findsOneWidget);
    expect(find.byKey(const ValueKey('garage-hero')), findsNothing);
    await t.drag(find.byKey(const ValueKey('garage-truck-list')), const Offset(0, 1200));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('garage-hero')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  for (final (size, scale) in const [
    (Size(360, 640), 1.3),
    (Size(390, 700), 1.3),
    (Size(390, 844), 1.3),
    (Size(768, 1024), 1.3),
    (Size(1200, 900), 1.3),
    (Size(1200, 600), 1.0),
  ]) {
    testWidgets('no overflow ${size.width.toInt()}x${size.height.toInt()} @$scale', (t) async {
      await pumpGarage(t, size, textScale: scale);
      expect(t.takeException(), isNull);
      // Cards stay compact even at 1.3x (< 76 x scale).
      expect(h(t, 'garage-card-WP-1001'), lessThanOrEqualTo(76 * scale + 4));
      await t.pumpWidget(const SizedBox());
    });
  }

  group('detail', () {
    const status = GarageVehicleStatus(
      vehicleId: 't1',
      vehicleNumber: 'WP-1',
      isBike: false,
      currentTotalKm: 1,
      kmSinceLastService: 1,
      serviceIntervalKm: 5000,
      deviceId: 7,
    );

    Future<void> pumpDetail(WidgetTester t, Size size, {double textScale = 1, String role = 'admin'}) async {
      TraccarService.fetchPositionsOverride = () async => <Map<String, dynamic>>[];
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('uA').set({'name': 'Admin', 'role': role});
      await db.collection(kVehicleKmCacheCollection).doc('WP-1').set({'vehicleNumber': 'WP-1', 'meterKm': 10320.5, 'km': 10320.5});
      await host(
        t,
        GarageVehicleDetailBody(
          status: status,
          onLogService: () {},
          firestoreOverride: db,
          currentUidOverride: 'uA',
          permsOverride: (dailyCheck: true, repair: true, parts: true),
        ),
        size,
        textScale: textScale,
      );
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('cluster, quick actions, tabs within target heights; tap targets >= 40', (t) async {
      await pumpDetail(t, const Size(390, 844));
      // Admin: includes the SET METER button (kept at a 40 px target).
      expect(h(t, 'meter-cluster'), lessThanOrEqualTo(175));
      expect(h(t, 'meter-digits'), inInclusiveRange(28, 32));
      expect(h(t, 'garage-sticky'), lessThanOrEqualTo(96));
      expect(h(t, 'garage-tabs'), 36);
      for (final a in ['service', 'history', 'daily-check', 'repair']) {
        expect(h(t, 'garage-action-$a'), greaterThanOrEqualTo(40), reason: a); // tap area
        expect(h(t, 'garage-action-pill-$a'), 36, reason: a); // visible pill
      }
      expect(t.getSize(find.byKey(const ValueKey('garage-log-service'))).height, greaterThanOrEqualTo(40));
      expect(t.getSize(find.byKey(const ValueKey('meter-set'))).height, greaterThanOrEqualTo(40));
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('non-admin cluster (no SET METER) <= 140 px', (t) async {
      await pumpDetail(t, const Size(390, 844), role: 'technical');
      expect(find.byKey(const ValueKey('meter-set')), findsNothing);
      expect(h(t, 'meter-cluster'), lessThanOrEqualTo(140));
      await t.pumpWidget(const SizedBox());
    });

    for (final (size, scale) in const [(Size(360, 640), 1.3), (Size(390, 480), 1.3), (Size(768, 1024), 1.3), (Size(1200, 900), 1.0)]) {
      testWidgets('detail no overflow ${size.width.toInt()}x${size.height.toInt()} @$scale', (t) async {
        await pumpDetail(t, size, textScale: scale);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });
    }
  });

  testWidgets('density flips with one value: comfortable cards are taller', (t) async {
    Widget card(GarageDensity d) => GarageTruckCard(
          key: ValueKey('c-${d.name}'),
          truckNumber: 'WP-${d.name}',
          ownership: TruckOwnership.company,
          km: 12000,
          alert: null,
          onTap: () {},
          onHistory: () {},
          density: d,
        );
    await host(t, Column(children: [card(GarageDensity.compact), card(GarageDensity.comfortable)]), const Size(390, 844));
    await t.pump();
    final compact = h(t, 'garage-card-WP-compact');
    final comfy = h(t, 'garage-card-WP-comfortable');
    expect(compact, lessThanOrEqualTo(76));
    expect(comfy, greaterThan(compact));
  });
}
