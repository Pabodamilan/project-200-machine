// Unloading-site account (role 'unloading_site', users/{uid}.unloadingSiteIds
// -> sites/{id}): the viewer header shows the site NAME (never the raw doc
// id), loads from unloading_feed/{siteId}/loads show, a missing site shows
// "Site not found" + a small id caption, and only admin/owner can change the
// assigned sites (Manage Users -> Edit Unloading Sites).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

const _siteId = 'Xk29fPq7LmZ3sT8vB1cD'; // a random-looking auto id
const _otherSiteId = 'Q7wE4rT1yU9iO0pA2sDf';

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin Alice', 'role': 'admin'});
  await db.collection('users').doc('uidOwner').set({'name': 'Owner Olu', 'role': 'owner'});
  await db.collection('users').doc('uidSup').set({'name': 'Sup Sam', 'role': 'supervisor'});
  await db.collection('users').doc('uidUnload').set({
    'name': 'Unload Una',
    'email': 'una@example.com',
    'role': 'unloading_site',
    'unloadingSiteIds': [_siteId],
  });
  await db.collection('sites').doc(_siteId).set({'name': 'Kelani Yard', 'canBeUnloadingSite': true});
  await db.collection('sites').doc(_otherSiteId).set({'name': 'Biyagama Dump', 'canBeUnloadingSite': true});
  await db.collection('sites').doc('loadOnly').set({'name': 'Quarry A', 'canBeUnloadingSite': false});
  final today = _ymd(DateTime.now());
  for (var i = 1; i <= 3; i++) {
    await db.collection('unloading_feed').doc(_siteId).collection('loads').doc('r$i').set({
      'billNumber': 'B-00$i',
      'lorryNumber': 'LM-643$i',
      'date': today,
      'time': Timestamp.now(),
      'unloadingSiteId': _siteId,
      'unloadingSiteName': 'Kelani Yard',
    });
  }
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  Future<void> settle(WidgetTester tester, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  void surface(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  group('resolveSiteName / siteDisplayName', () {
    test('name, fallback, loading, not found — never the raw id', () {
      expect(siteDisplayName(siteId: _siteId, loaded: true, siteData: {'name': ' Kelani Yard '}),
          'Kelani Yard');
      expect(siteDisplayName(siteId: _siteId, loaded: false, fallbackName: 'Feed Name'), 'Feed Name');
      expect(siteDisplayName(siteId: _siteId, loaded: false), 'Loading...');
      expect(siteDisplayName(siteId: _siteId, loaded: true), kSiteNotFoundLabel);
      expect(siteDisplayName(siteId: _siteId, loaded: true, siteData: {'name': '  '}), kSiteNotFoundLabel);
    });
  });

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';

    testWidgets('viewer shows the site NAME and its loads ($label)', (tester) async {
      surface(tester, size);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: UnloadingSiteViewerScreen(
          name: 'Unload Una',
          unloadingSiteIds: const [_siteId],
          firestoreOverride: db,
        ),
      ));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Kelani Yard'), findsOneWidget);
      expect(find.textContaining(_siteId), findsNothing);
      for (var i = 1; i <= 3; i++) {
        expect(find.text('B-00$i'), findsOneWidget);
        expect(find.text('LM-643$i'), findsOneWidget);
      }
    });
  }

  testWidgets('site NAME shows even when the feed is empty (was the raw id)', (tester) async {
    surface(tester, const Size(390, 844));
    final db = await _fixture();
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: UnloadingSiteViewerScreen(
        name: 'Unload Una',
        unloadingSiteIds: const [_otherSiteId],
        firestoreOverride: db,
      ),
    ));
    await settle(tester);
    expect(find.text('Biyagama Dump'), findsOneWidget);
    expect(find.textContaining(_otherSiteId), findsNothing);
    expect(find.textContaining('No loads recorded for this period'), findsOneWidget);
  });

  testWidgets('deleted site -> "Site not found" + small id caption', (tester) async {
    surface(tester, const Size(390, 844));
    final db = await _fixture();
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: UnloadingSiteViewerScreen(
        name: 'Unload Una',
        unloadingSiteIds: const ['GoneSite123'],
        firestoreOverride: db,
      ),
    ));
    await settle(tester);
    expect(find.text(kSiteNotFoundLabel), findsOneWidget);
    final caption = tester.widget<Text>(find.byKey(const ValueKey('site-id-caption-GoneSite123')));
    expect(caption.data, 'id: GoneSite123');
    expect(caption.style!.fontSize, lessThanOrEqualTo(11));
  });

  group('saveUnloadingSiteAssignment', () {
    test('admin and owner can change; supervisor / the account itself cannot', () async {
      final db = await _fixture();
      await saveUnloadingSiteAssignment(
          db: db, actorUid: 'uidAdmin', targetUid: 'uidUnload', siteIds: [_otherSiteId]);
      var doc = await db.collection('users').doc('uidUnload').get();
      expect(doc['unloadingSiteIds'], [_otherSiteId]);
      // Other fields untouched.
      expect(doc['role'], 'unloading_site');
      expect(doc['name'], 'Unload Una');

      await saveUnloadingSiteAssignment(
          db: db, actorUid: 'uidOwner', targetUid: 'uidUnload', siteIds: [_siteId]);
      doc = await db.collection('users').doc('uidUnload').get();
      expect(doc['unloadingSiteIds'], [_siteId]);

      for (final actor in ['uidSup', 'uidUnload', '']) {
        await expectLater(
          saveUnloadingSiteAssignment(
              db: db, actorUid: actor, targetUid: 'uidUnload', siteIds: [_otherSiteId]),
          throwsA(isA<SiteAssignmentException>()),
        );
      }
      doc = await db.collection('users').doc('uidUnload').get();
      expect(doc['unloadingSiteIds'], [_siteId]);
    });
  });

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('Manage Users: admin changes the unloading site ($label)', (tester) async {
      surface(tester, size);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin'),
      ));
      await settle(tester);
      expect(tester.takeException(), isNull);

      final summary = find.byKey(const ValueKey('manage-users-unloading-sites-uidUnload'));
      await tester.scrollUntilVisible(summary, 200, scrollable: find.byType(Scrollable).last);
      expect(find.descendant(of: summary, matching: find.text('Sites: Kelani Yard')), findsOneWidget);

      // Narrow screens: the row's action buttons scroll sideways.
      await tester.ensureVisible(find.byKey(const ValueKey('manage-users-edit-unloading-sites-uidUnload')));
      await settle(tester, 2);
      await tester.tap(find.byKey(const ValueKey('manage-users-edit-unloading-sites-uidUnload')));
      await settle(tester, 4);
      // Unloading-capable sites by name; loading-only excluded.
      expect(find.byKey(const ValueKey('edit-unloading-sites-$_siteId')), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-unloading-sites-$_otherSiteId')), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-unloading-sites-loadOnly')), findsNothing);

      // Search narrows the list.
      await tester.enterText(find.byKey(const ValueKey('edit-unloading-sites-search')), 'biya');
      await settle(tester, 2);
      expect(find.byKey(const ValueKey('edit-unloading-sites-$_siteId')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('edit-unloading-sites-$_otherSiteId')));
      await tester.enterText(find.byKey(const ValueKey('edit-unloading-sites-search')), '');
      await settle(tester, 2);
      await tester.tap(find.byKey(const ValueKey('edit-unloading-sites-$_siteId')));
      await settle(tester, 1);
      await tester.tap(find.byKey(const ValueKey('edit-unloading-sites-save')));
      await settle(tester, 4);
      expect(tester.takeException(), isNull);

      final doc = await db.collection('users').doc('uidUnload').get();
      expect(doc['unloadingSiteIds'], [_otherSiteId]);
      expect(find.byKey(const ValueKey('edit-unloading-sites-save')), findsNothing);
      expect(find.descendant(of: summary, matching: find.text('Sites: Biyagama Dump')), findsOneWidget);
    });
  }

  testWidgets('Manage Users opened by a supervisor uid: save refused, nothing written',
      (tester) async {
    surface(tester, const Size(1200, 900));
    final db = await _fixture();
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'uidSup'),
    ));
    await settle(tester);
    final edit = find.byKey(const ValueKey('manage-users-edit-unloading-sites-uidUnload'));
    await tester.scrollUntilVisible(edit, 200, scrollable: find.byType(Scrollable).last);
    await tester.tap(edit);
    await settle(tester, 4);
    await tester.tap(find.byKey(const ValueKey('edit-unloading-sites-$_otherSiteId')));
    await tester.tap(find.byKey(const ValueKey('edit-unloading-sites-save')));
    await settle(tester, 4);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('edit-unloading-sites-error'))).data,
      contains('Only an admin or owner'),
    );
    final doc = await db.collection('users').doc('uidUnload').get();
    expect(doc['unloadingSiteIds'], [_siteId]);
  });

  testWidgets('Manage Users: an assigned site that no longer exists is listed by "Site not found"',
      (tester) async {
    surface(tester, const Size(1200, 900));
    final db = await _fixture();
    await db.collection('users').doc('uidUnload').update({
      'unloadingSiteIds': ['GoneSite123'],
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin'),
    ));
    await settle(tester);
    final summary = find.byKey(const ValueKey('manage-users-unloading-sites-uidUnload'));
    await tester.scrollUntilVisible(summary, 200, scrollable: find.byType(Scrollable).last);
    expect(find.descendant(of: summary, matching: find.text('Sites: $kSiteNotFoundLabel')),
        findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('manage-users-edit-unloading-sites-uidUnload')));
    await settle(tester, 4);
    expect(find.byKey(const ValueKey('edit-unloading-sites-missing-GoneSite123')), findsOneWidget);
    expect(find.byKey(const ValueKey('site-id-caption-GoneSite123')), findsOneWidget);
  });

  group('regression: role supervisor (loading-site supervisors) unchanged', () {
    test('destinations', () {
      expect(resolveSupervisorDestinations({'role': 'supervisor'}), [SupervisorDestination.site]);
      expect(
        resolveSupervisorDestinations({'role': 'supervisor', 'canAccessFuel': true}),
        [SupervisorDestination.site, SupervisorDestination.fuel],
      );
    });

    testWidgets('SupervisorHome lands straight on Site work', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: SupervisorHome(
          name: 'Sup Sam',
          userData: const {'role': 'supervisor'},
          uid: 'uidSup',
          destinationBuilderOverride: (d) => Text('DEST $d'),
        ),
      ));
      await tester.pump();
      expect(find.text('DEST ${SupervisorDestination.site}'), findsOneWidget);
    });
  });
}
