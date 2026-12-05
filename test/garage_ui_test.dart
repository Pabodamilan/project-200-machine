// Garage redesign: fleet health counts, the animated hero + ring (paused /
// static rules, disposal), truck cards, GarageScreen list + navigation,
// per-truck quick actions (permission-gated) + tabs, layouts.
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/app_theme.dart';
import 'package:project_200_machine/garage_ui.dart';
import 'package:project_200_machine/main.dart';
import 'package:project_200_machine/vehicle_meter_logic.dart' show ClusterMotion;

ServiceAlert _alert(String truck, String severity,
        {String kind = ServiceAlertKind.serviceDue, double? dueKm, double? currentKm, double? overByKm}) =>
    ServiceAlert(
      kind: kind,
      severity: severity,
      audience: ServiceAlertAudience.both,
      vehicleNumber: truck,
      title: 't',
      detail: 'd',
      dueKm: dueKm,
      currentKm: currentKm,
      overByKm: overByKm,
    );

final _alerts = [
  _alert('WP-1', ServiceAlertSeverity.overdue, overByKm: 320, dueKm: 10000, currentKm: 10320),
  _alert('WP-2', ServiceAlertSeverity.dueSoon, dueKm: 20000, currentKm: 19600),
  _alert('WP-3', ServiceAlertSeverity.info, kind: ServiceAlertKind.serviceAwaitingApproval),
  _alert('WP-4', ServiceAlertSeverity.kmUnknown),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(() {
    UserDirectory.reset();
    VehicleKmCache.reset();
  });

  group('fleet health', () {
    test('counts per truck from the same alerts (worst per truck)', () {
      final r = garageFleetHealth(truckNumbers: ['WP-1', 'WP-2', 'WP-3', 'WP-4', 'WP-5', 'WP-6'], alerts: _alerts);
      final c = r.counts;
      expect((c.ok, c.dueSoon, c.overdue, c.awaiting, c.unknown, c.total), (2, 1, 1, 1, 1, 6));
      expect(c.worst, GarageHealth.overdue);
      expect(r.worstByTruck['WP-5'], isNull);
      expect(const GarageFleetCounts(ok: 3, awaiting: 1).worst, GarageHealth.awaiting);
    });

    test('next service text + ring only from what the alert says', () {
      expect(garageNextServiceText(_alerts[0]).text, 'Overdue by 320 km');
      expect(garageNextServiceText(_alerts[1]).text, '400 km left');
      expect(garageNextServiceText(_alerts[1]).ring, closeTo(0.6, 1e-9));
      expect(garageNextServiceText(_alerts[2]).text, 'Awaiting approval');
      expect(garageNextServiceText(_alerts[3]).text, 'Km unknown');
      expect(garageNextServiceText(null).text, 'Up to date');
    });

    test('status text colours meet WCAG AA on white and on their tint', () {
      double lum(Color c) {
        double ch(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
        return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
      }

      double ratio(Color a, Color b) {
        final l1 = lum(a), l2 = lum(b);
        return (l1 > l2 ? l1 + 0.05 : l2 + 0.05) / (l1 > l2 ? l2 + 0.05 : l1 + 0.05);
      }

      for (final h in GarageHealth.values) {
        expect(ratio(GarageTokens.fg(h), Colors.white), greaterThanOrEqualTo(4.5), reason: h.name);
        expect(ratio(GarageTokens.fg(h), GarageTokens.bg(h)), greaterThanOrEqualTo(4.5), reason: '${h.name} on bg');
      }
      expect(ratio(GarageTokens.heroText, GarageTokens.heroBg), greaterThanOrEqualTo(4.5));
      expect(ratio(GarageTokens.heroMuted, GarageTokens.heroBg), greaterThanOrEqualTo(4.5));
    });
  });

  Future<void> host(WidgetTester tester, Widget child,
      {Size size = const Size(1200, 900), bool reduced = false, double textScale = 1}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced, textScaler: TextScaler.linear(textScale)),
          child: Scaffold(body: child),
        ),
      ),
    ));
  }

  group('hero', () {
    testWidgets('ring renders counts and updates them; scene animates', (tester) async {
      final counts = ValueNotifier(const GarageFleetCounts(ok: 3, dueSoon: 1, overdue: 1));
      await host(
          tester,
          ValueListenableBuilder<GarageFleetCounts>(
              valueListenable: counts, builder: (_, c, _) => GarageHero(counts: c)));
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.widget<Text>(find.byKey(const ValueKey('garage-ring-total'))).data, '5');
      expect(find.textContaining('1 Overdue', findRichText: true), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isTrue); // the scene loop is running
      counts.value = const GarageFleetCounts(ok: 6, overdue: 2);
      await tester.pump(const Duration(milliseconds: 100));
      final mid = int.parse(tester.widget<Text>(find.byKey(const ValueKey('garage-ring-total'))).data!);
      expect(mid, inInclusiveRange(5, 8));
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.widget<Text>(find.byKey(const ValueKey('garage-ring-total'))).data, '8');
      expect(find.textContaining('2 Overdue', findRichText: true), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox()); // controller disposed: no pending timers / tickers
    });

    testWidgets('reduced motion: static hero, final numbers at once', (tester) async {
      await host(tester, const GarageHero(counts: GarageFleetCounts(ok: 4, awaiting: 1)), reduced: true);
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('garage-ring-total'))).data, '5');
      await tester.pump(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse); // nothing animating
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('paused when the app goes to the background', (tester) async {
      await host(tester, const GarageHero(counts: GarageFleetCounts(ok: 1)));
      await tester.pump(const Duration(milliseconds: 600));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    for (final size in const [Size(360, 640), Size(390, 844), Size(768, 1024), Size(1200, 900)]) {
      testWidgets('hero fits at ${size.width.toInt()} px, text scale 1.3', (tester) async {
        await host(
          tester,
          Padding(
            padding: const EdgeInsets.all(12),
            child: GarageHero(counts: const GarageFleetCounts(ok: 30, dueSoon: 5, overdue: 3, awaiting: 2, unknown: 1), compact: size.width < 600),
          ),
          size: size,
          textScale: 1.3,
        );
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });

  group('truck card', () {
    testWidgets('status, ownership, km, next service, gps dot', (tester) async {
      var taps = 0, history = 0;
      await host(
        tester,
        Column(children: [
          GarageTruckCard(
            truckNumber: 'WP-1',
            ownership: TruckOwnership.company,
            km: 10320.6,
            alert: _alerts[0],
            gps: ClusterMotion.moving,
            onTap: () => taps++,
            onHistory: () => history++,
          ),
          GarageTruckCard(
            truckNumber: 'WP-9',
            ownership: TruckOwnership.private,
            km: null,
            alert: null,
            onTap: () {},
            onHistory: () {},
          ),
        ]),
        size: const Size(390, 844),
      );
      await tester.pumpAndSettle();
      expect(find.text('OVERDUE'), findsOneWidget);
      expect(find.text('Company'), findsOneWidget);
      expect(find.text('Private'), findsOneWidget);
      expect(find.text('Overdue by 320 km'), findsOneWidget);
      expect(find.text('Up to date'), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-km-WP-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-km-WP-9')), findsNothing);
      expect(find.byKey(const ValueKey('garage-gps-moving')), findsOneWidget);
      await tester.tap(find.text('WP-1'));
      await tester.tap(find.byTooltip('View History').first);
      expect((taps, history), (1, 1));
    });
  });

  group('GarageScreen', () {
    Future<FakeFirebaseFirestore> fixture() async {
      final db = FakeFirebaseFirestore();
      for (var i = 1; i <= 6; i++) {
        await db.collection('trucks').doc('t$i').set({
          'truckNumber': 'WP-$i',
          'isCompanyTruck': true,
          'gpsDeviceId': 'DEV$i',
        });
      }
      await db.collection('trucks').doc('nogps').set({'truckNumber': 'WP-X', 'isCompanyTruck': true});
      await db.collection(kVehicleKmCacheCollection).doc('WP-1').set({'vehicleNumber': 'WP-1', 'km': 10320.0});
      return db;
    }

    Future<void> pumpGarage(WidgetTester tester, Size size, {double textScale = 1, bool reduced = true}) async {
      final db = await fixture();
      await host(
        tester,
        GarageScreen(
          name: 'Tech',
          firestoreOverride: db,
          alertsFutureOverride: Future.value((qualifies: true, alerts: _alerts, hasPartialData: false, canDoService: true)),
        ),
        size: size,
        textScale: textScale,
        reduced: reduced,
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('hero counts + cards for the company GPS trucks', (tester) async {
      await pumpGarage(tester, const Size(390, 844));
      expect(tester.widget<Text>(find.byKey(const ValueKey('garage-ring-total'))).data, '6');
      expect(find.byKey(const ValueKey('garage-truck-list')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-truck-WP-X')), findsNothing); // no GPS device -> not listed (unchanged)
      expect(find.byKey(const ValueKey('garage-truck-WP-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-km-WP-1')), findsOneWidget);
      expect(find.text('Overdue by 320 km'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('grid on tablet width, list + side pane on desktop', (tester) async {
      await pumpGarage(tester, const Size(768, 1024));
      expect(find.byKey(const ValueKey('garage-truck-grid')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await pumpGarage(tester, const Size(1200, 900));
      expect(find.byKey(const ValueKey('garage-truck-list')), findsOneWidget);
      expect(find.text('Select a truck to view service status.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('phone: tapping a card opens the same truck detail screen', (tester) async {
      VehicleKmCache.devicesFetcherOverride = () async => <Map<String, dynamic>>[];
      await pumpGarage(tester, const Size(390, 844));
      await tester.tap(find.text('WP-2'));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.widgetWithText(AppBar, 'WP-2'), findsOneWidget);
      expect(find.text('No GPS data available for this truck.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    for (final (size, scale) in const [
      (Size(360, 640), 1.3),
      (Size(390, 844), 1.0),
      (Size(390, 500), 1.3),
      (Size(768, 1024), 1.3),
      (Size(1200, 900), 1.0),
      (Size(1200, 480), 1.3),
    ]) {
      testWidgets('no overflow ${size.width.toInt()}x${size.height.toInt()} @${scale}x', (tester) async {
        await pumpGarage(tester, size, textScale: scale, reduced: false);
        await tester.pump(const Duration(milliseconds: 700));
        expect(tester.takeException(), isNull);
        if (size.height < 560) expect(find.byKey(const ValueKey('garage-hero-strip')), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });

  group('truck detail', () {
    const status = GarageVehicleStatus(
      vehicleId: 't1',
      vehicleNumber: 'WP-1',
      isBike: false,
      currentTotalKm: 10320,
      kmSinceLastService: 4200,
      serviceIntervalKm: 5000,
      deviceId: 7,
    );

    Future<FakeFirebaseFirestore> pumpDetail(WidgetTester tester, ({bool dailyCheck, bool repair, bool parts}) perms,
        {Size size = const Size(390, 844), double textScale = 1}) async {
      TraccarService.fetchPositionsOverride = () async => <Map<String, dynamic>>[];
      TraccarService.fetchDistanceSummaryOverride = ({required deviceId, required from, required to}) async => 1000;
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('uA').set({'name': 'Tech', 'role': 'technical'});
      await db.collection(kVehicleKmCacheCollection).doc('WP-1').set({'vehicleNumber': 'WP-1', 'meterKm': 10320.0, 'km': 10320.0});
      await db.collection('trucks').doc('t1').collection(kServiceHistorySubcollection).add({
        'serviceDate': Timestamp.fromDate(DateTime(2026, 11, 1)),
        'meterReading': 5320.0,
        'serviceNote': 'Oil + filter',
        'loggedBy': 'Tech',
      });
      var logged = 0;
      await host(
        tester,
        GarageVehicleDetailBody(
          status: status,
          userName: 'Tech',
          onLogService: () => logged++,
          firestoreOverride: db,
          currentUidOverride: 'uA',
          permsOverride: perms,
        ),
        size: size,
        textScale: textScale,
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      return db;
    }

    Future<void> done(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      TraccarService.fetchPositionsOverride = null;
      TraccarService.fetchDistanceSummaryOverride = null;
    }

    testWidgets('quick actions follow permissions', (tester) async {
      await pumpDetail(tester, (dailyCheck: false, repair: false, parts: false));
      expect(find.byKey(const ValueKey('garage-action-service')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-action-history')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-action-daily-check')), findsNothing);
      expect(find.byKey(const ValueKey('garage-action-repair')), findsNothing);
      expect(find.byKey(const ValueKey('garage-tab-Parts')), findsNothing);
      await done(tester);
      await pumpDetail(tester, (dailyCheck: true, repair: true, parts: true));
      expect(find.byKey(const ValueKey('garage-action-daily-check')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-action-repair')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-tab-Parts')), findsOneWidget);
      await done(tester);
    });

    testWidgets('cluster header + tabs: overview, services, history, parts', (tester) async {
      await pumpDetail(tester, (dailyCheck: true, repair: true, parts: true), size: const Size(1200, 900));
      expect(find.byKey(const ValueKey('meter-cluster')), findsOneWidget);
      expect(find.byKey(const ValueKey('garage-tab-body-overview')), findsOneWidget);
      expect(find.text('KM Since Last Service: 4200.0 km / 5000 km'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('garage-tab-Services')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('garage-tab-body-services')), findsOneWidget);
      expect(find.byKey(const ValueKey('meter-next-services')), findsOneWidget);
      expect(find.text('Service Types'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('garage-tab-History')));
      await tester.pumpAndSettle();
      expect(find.text('Oil + filter'), findsOneWidget);
      expect(find.text('Meter Reading: 5320.0 km'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('garage-tab-Parts')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('garage-open-parts')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await done(tester);
    });

    testWidgets('Service action = the existing Log Service callback', (tester) async {
      var logged = 0;
      TraccarService.fetchPositionsOverride = () async => <Map<String, dynamic>>[];
      await host(
        tester,
        GarageVehicleDetailBody(
          status: status,
          onLogService: () => logged++,
          firestoreOverride: FakeFirebaseFirestore(),
          permsOverride: (dailyCheck: false, repair: false, parts: false),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('garage-action-service')));
      await tester.tap(find.byKey(const ValueKey('garage-log-service')));
      expect(logged, 2);
      await done(tester);
    });

    for (final (size, scale) in const [
      (Size(360, 640), 1.3),
      (Size(390, 844), 1.0),
      (Size(390, 480), 1.3),
      (Size(768, 1024), 1.3),
      (Size(1200, 900), 1.0),
    ]) {
      testWidgets('detail no overflow ${size.width.toInt()}x${size.height.toInt()} @${scale}x', (tester) async {
        await pumpDetail(tester, (dailyCheck: true, repair: true, parts: true), size: size, textScale: scale);
        expect(tester.takeException(), isNull);
        await tester.drag(find.byKey(const ValueKey('garage-detail')), const Offset(0, -500));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const ValueKey('garage-sticky')), findsOneWidget); // pinned
        expect(tester.takeException(), isNull);
        await done(tester);
      });
    }
  });
}

