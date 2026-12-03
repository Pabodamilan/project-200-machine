// Site GPS location: Google Maps link / coordinate parser, share link,
// truck GPS fix selection + stale warning, and SiteLocationEditor (4 ways
// to set a point, add / replace, only gpsLocations written, open / copy /
// share, admin / owner only, 390 / 1200 px).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';
import 'package:project_200_machine/site_location.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  group('parseMapsLinkOrCoordinates', () {
    const p = GeoPointValue(7.290600, 80.633700);
    final ok = <String, GeoPointValue>{
      'https://maps.google.com/?q=7.2906,80.6337': p,
      'https://www.google.com/maps?q=7.2906%2C80.6337&z=17': p,
      'https://www.google.com/maps/search/?api=1&query=7.290600,80.633700': p,
      'https://www.google.com/maps/@7.2906,80.6337,17z': p,
      'https://www.google.com/maps/place/Kandy/@7.29,80.63,15z/data=!3m1!4b1!4m6!3m5!1s0x0:0x0!8m2!3d7.2906!4d80.6337': p,
      'https://www.google.com/maps/place/7.2906,80.6337': p,
      'https://www.google.com/maps/search/7.2906,+80.6337': p,
      '7.2906, 80.6337': p,
      '  7.2906 ,80.6337  ': p,
      '7.2906 80.6337': p,
      'geo:7.2906,80.6337?z=17': p,
      '-33.8688, 151.2093': const GeoPointValue(-33.8688, 151.2093),
      'https://maps.google.com/?ll=-12.5,-77.25': const GeoPointValue(-12.5, -77.25),
    };
    ok.forEach((input, expected) {
      test('parses: $input', () {
        final r = parseMapsLinkOrCoordinates(input);
        expect(r.ok, isTrue, reason: r.error);
        expect(r.point!.latitude, closeTo(expected.latitude, 1e-9));
        expect(r.point!.longitude, closeTo(expected.longitude, 1e-9));
      });
    });

    test('!3d!4d place pin wins over the @ view centre', () {
      final r = parseMapsLinkOrCoordinates(
          'https://www.google.com/maps/place/X/@7.0,80.0,12z/data=!3d7.5!4d80.5');
      expect(r.point, const GeoPointValue(7.5, 80.5));
    });

    test('invalid text / out of range -> clear error', () {
      for (final bad in ['', 'hello', 'https://www.google.com/maps/place/Kandy', '95.0, 80.0', '7.0, 190.0', '0,0']) {
        final r = parseMapsLinkOrCoordinates(bad);
        expect(r.ok, isFalse, reason: bad);
        expect(r.error, isNotEmpty);
        expect(r.isShortLink, isFalse);
      }
    });

    test('short link -> guidance, no crash', () {
      for (final s in ['https://maps.app.goo.gl/AbCdEf123', 'https://goo.gl/maps/xyz']) {
        final r = parseMapsLinkOrCoordinates(s);
        expect(r.ok, isFalse);
        expect(r.isShortLink, isTrue);
        expect(r.error, kShortMapsLinkMessage);
        expect(r.error, contains('copy the full link'));
      }
    });

    test('share link: 6 decimals', () {
      expect(googleMapsLinkFor(7.2906, 80.63370012),
          'https://www.google.com/maps/search/?api=1&query=7.290600,80.633700');
      expect(googleMapsLinkFor(-33.8688, 151.2093),
          'https://www.google.com/maps/search/?api=1&query=-33.868800,151.209300');
    });
  });

  group('truck GPS fix', () {
    final now = DateTime(2026, 12, 1, 10, 0);
    final devices = [
      {'id': 11, 'uniqueId': '9210188280'},
      {'id': 12, 'uniqueId': '555'},
    ];
    final positions = [
      {'deviceId': 11, 'latitude': 7.1, 'longitude': 80.1, 'speed': 0.0, 'fixTime': now.subtract(const Duration(minutes: 3)).toUtc().toIso8601String()},
      {'deviceId': 12, 'latitude': 6.9, 'longitude': 79.9, 'speed': 10.0, 'fixTime': now.subtract(const Duration(hours: 2)).toUtc().toIso8601String()},
    ];
    test('gpsDeviceId -> device -> latest position; stale after 15 min', () {
      final fresh = truckGpsFixFrom(gpsDeviceId: ' 9210188280 ', devices: devices, positions: positions)!;
      expect(fresh.point, const GeoPointValue(7.1, 80.1));
      expect(fresh.isStale(now), isFalse);
      expect(formatFixAge(fresh.age(now)), '3 min ago');
      final old = truckGpsFixFrom(gpsDeviceId: '555', devices: devices, positions: positions)!;
      expect(old.isStale(now), isTrue);
      expect(old.speedKmh, closeTo(18.52, 0.01));
      expect(truckGpsFixFrom(gpsDeviceId: 'nope', devices: devices, positions: positions), isNull);
    });
  });

  group('applySiteLocation', () {
    test('add / replace write only gpsLocations; legacy point folded in', () async {
      final db = FakeFirebaseFirestore();
      await db.collection('sites').doc('s1').set({
        'name': 'Site A',
        'location': 'Kandy',
        'latitude': 7.0,
        'longitude': 80.0,
        'canBeUnloadingSite': true,
        'assignedSupervisorUid': 'u1',
      });
      await applySiteLocation(db: db, siteId: 's1', point: const GeoPointValue(7.5, 80.5), label: 'GATE B');
      var d = (await db.collection('sites').doc('s1').get()).data()!;
      expect(d['gpsLocations'], [
        {'latitude': 7.0, 'longitude': 80.0, 'label': 'Original Location'},
        {'latitude': 7.5, 'longitude': 80.5, 'label': 'GATE B'},
      ]);
      await applySiteLocation(
        db: db,
        siteId: 's1',
        point: const GeoPointValue(7.6, 80.6),
        label: 'MAIN GATE',
        mode: SiteLocationSaveMode.replace,
        replaceIndex: 0,
      );
      d = (await db.collection('sites').doc('s1').get()).data()!;
      expect((d['gpsLocations'] as List).first, {'latitude': 7.6, 'longitude': 80.6, 'label': 'MAIN GATE'});
      expect((d['gpsLocations'] as List).length, 2);
      // Everything else untouched (legacy fields kept, as before).
      expect(d['name'], 'Site A');
      expect(d['location'], 'Kandy');
      expect(d['latitude'], 7.0);
      expect(d['longitude'], 80.0);
      expect(d['canBeUnloadingSite'], isTrue);
      expect(d['assignedSupervisorUid'], 'u1');
    });
  });

  group('SiteLocationEditor', () {
    Future<FakeFirebaseFirestore> fixture({bool withPoint = false}) async {
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
      await db.collection('users').doc('uidOwner').set({'name': 'Owner', 'role': 'owner'});
      await db.collection('users').doc('uidSup').set({'name': 'Sup', 'role': 'supervisor'});
      await db.collection('sites').doc('s1').set({
        'name': 'Site A',
        'location': 'Kandy',
        if (withPoint) 'gpsLocations': [
          {'latitude': 7.2906, 'longitude': 80.6337, 'label': 'MAIN GATE'},
        ],
      });
      await db.collection('trucks').doc('t1').set({'truckNumber': 'WP-1234', 'gpsDeviceId': '999', 'isCompanyTruck': true});
      await db.collection('trucks').doc('t2').set({'truckNumber': 'WP-0000'}); // no GPS -> not offered
      return db;
    }

    Future<void> settle(WidgetTester tester, [int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> pump(
      WidgetTester tester,
      FirebaseFirestore db, {
      String uid = 'uidAdmin',
      Size size = const Size(1200, 900),
      TruckGpsFix? fix,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: SiteLocationEditor(
              siteId: 's1',
              siteName: 'Site A',
              firestoreOverride: db,
              currentUidOverride: uid,
              currentPositionOverride: () async => const GeoPointValue(6.9271, 79.8612),
              truckFixOverride: (id) async => id == '999' ? fix : null,
              nowOverride: () => DateTime(2026, 12, 1, 10),
              mapBuilderOverride: (initial, onPicked) => Center(
                child: ElevatedButton(
                  key: const ValueKey('fake-map-tap'),
                  onPressed: () => onPicked(const GeoPointValue(7.4, 80.4)),
                  child: const Text('tap map'),
                ),
              ),
            ),
          ),
        ),
      ));
      await settle(tester);
    }

    Future<Map<String, dynamic>> site(FirebaseFirestore db) async =>
        (await db.collection('sites').doc('s1').get()).data()!;

    Future<void> chooseSource(WidgetTester tester, String source) async {
      await tester.tap(find.byKey(const ValueKey('site-location-set')));
      await settle(tester, 3);
      await tester.tap(find.byKey(ValueKey('site-location-source-$source')));
      await settle(tester, 3);
    }

    Future<void> save(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('site-location-confirm-save')));
      await settle(tester, 3);
    }

    for (final size in [const Size(390, 844), const Size(1200, 900)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';

      testWidgets('current location -> saved, other fields unchanged ($label)', (tester) async {
        final db = await fixture();
        await pump(tester, db, size: size);
        expect(find.byKey(const ValueKey('site-location-none')), findsOneWidget);
        await chooseSource(tester, 'current');
        expect(find.text('6.927100, 79.861200'), findsOneWidget);
        await save(tester);
        final d = await site(db);
        expect(d['gpsLocations'], [
          {'latitude': 6.9271, 'longitude': 79.8612, 'label': 'CURRENT LOCATION'},
        ]);
        expect(d['name'], 'Site A');
        expect(d['location'], 'Kandy');
        expect(tester.takeException(), isNull);
      });

      testWidgets('truck GPS: picker, last seen, stale warning, confirm saves ($label)', (tester) async {
        final db = await fixture();
        await pump(
          tester,
          db,
          size: size,
          fix: TruckGpsFix(
            point: const GeoPointValue(7.111111, 80.222222),
            fixTime: DateTime(2026, 12, 1, 9, 20), // 40 min old
            speedKmh: 0,
          ),
        );
        await chooseSource(tester, 'truck');
        expect(find.byKey(const ValueKey('site-location-truck-WP-0000')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('site-location-truck-WP-1234')));
        await settle(tester, 3);
        expect(tester.widget<Text>(find.byKey(const ValueKey('site-location-truck-last-seen'))).data,
            'Last seen 40 min ago, 0 km/h');
        expect(find.byKey(const ValueKey('site-location-truck-stale')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('site-location-truck-use')));
        await settle(tester, 3);
        await save(tester);
        final pts = (await site(db))['gpsLocations'] as List;
        expect(pts.single, {'latitude': 7.111111, 'longitude': 80.222222, 'label': 'TRUCK WP-1234 GPS'});
        expect(tester.takeException(), isNull);
      });

      testWidgets('map pick (mocked map) -> replace existing point ($label)', (tester) async {
        final db = await fixture(withPoint: true);
        await pump(tester, db, size: size);
        await chooseSource(tester, 'map');
        await tester.tap(find.byKey(const ValueKey('fake-map-tap')));
        await settle(tester, 2);
        expect(tester.widget<Text>(find.byKey(const ValueKey('site-map-picked'))).data, '7.400000, 80.400000');
        await tester.tap(find.byKey(const ValueKey('site-map-use')));
        await settle(tester, 3);
        await tester.tap(find.byKey(const ValueKey('site-location-mode-replace-0')));
        await settle(tester, 1);
        await save(tester);
        final pts = (await site(db))['gpsLocations'] as List;
        expect(pts, [
          {'latitude': 7.4, 'longitude': 80.4, 'label': 'MAP PICK'},
        ]);
        expect(tester.takeException(), isNull);
      });

      testWidgets('paste link: short link guidance, then a full link adds a point ($label)', (tester) async {
        final db = await fixture(withPoint: true);
        await pump(tester, db, size: size);
        await chooseSource(tester, 'link');
        final input = find.byKey(const ValueKey('site-location-link-input'));
        await tester.enterText(input, 'https://maps.app.goo.gl/abc');
        await settle(tester, 1);
        expect(tester.widget<Text>(find.byKey(const ValueKey('site-location-link-error'))).data,
            kShortMapsLinkMessage);
        expect(tester.widget<ElevatedButton>(find.byKey(const ValueKey('site-location-link-use'))).onPressed,
            isNull);
        await tester.enterText(input, 'https://www.google.com/maps/@7.3,80.7,17z');
        await settle(tester, 1);
        expect(find.byKey(const ValueKey('site-location-link-found')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('site-location-link-use')));
        await settle(tester, 3);
        await save(tester); // default: add as a new point
        final pts = (await site(db))['gpsLocations'] as List;
        expect(pts.length, 2);
        expect(pts.last, {'latitude': 7.3, 'longitude': 80.7, 'label': 'MAPS LINK'});
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('copy link + share copy the Google Maps link', (tester) async {
      final db = await fixture(withPoint: true);
      String? clip;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await pump(tester, db);
      await tester.tap(find.byKey(const ValueKey('site-location-copy-0')));
      await settle(tester, 1);
      expect(clip, 'https://www.google.com/maps/search/?api=1&query=7.290600,80.633700');
      await tester.tap(find.byKey(const ValueKey('site-location-share-0')));
      await settle(tester, 1);
      expect(clip, 'Site A — MAIN GATE: https://www.google.com/maps/search/?api=1&query=7.290600,80.633700');
      expect(find.byKey(const ValueKey('site-location-open-0')), findsOneWidget);
    });

    testWidgets('non-admin: read-only (no Set location / delete); owner can', (tester) async {
      final db = await fixture(withPoint: true);
      await pump(tester, db, uid: 'uidSup');
      expect(find.byKey(const ValueKey('site-location-set')), findsNothing);
      expect(find.byKey(const ValueKey('site-location-delete-0')), findsNothing);
      expect(find.byKey(const ValueKey('site-location-copy-0')), findsOneWidget);
      await pump(tester, db, uid: 'uidOwner');
      expect(find.byKey(const ValueKey('site-location-set')), findsOneWidget);
    });
  });
}
