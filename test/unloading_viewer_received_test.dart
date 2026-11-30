// Unloading viewer: display-only serial numbers (1..N, page offset, follow
// sort / filters), arrival "Received" ticks (merge write of the four
// received* fields only, untick clears, double-tap guard, no optimistic UI,
// permission-denied message), All / Received / Not received filter, counters,
// role / site gating, and every feed rewrite preserving the marks.
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

const _a = 'siteA';
const _b = 'siteB';

String _day(int daysAgo) => unloadingFeedDateKey(DateTime.now().subtract(Duration(days: daysAgo)));

Future<FakeFirebaseFirestore> _fixture({int loadsA = 3}) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidUna').set({'name': 'Una', 'role': 'unloading_site', 'unloadingSiteIds': [_a]});
  await db.collection('users').doc('uidMgmt').set({'name': 'Mia', 'role': 'management'});
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
  await db.collection('sites').doc(_a).set({'name': 'Site A', 'canBeUnloadingSite': true});
  await db.collection('sites').doc(_b).set({'name': 'Site B', 'canBeUnloadingSite': true});
  for (var i = 1; i <= loadsA; i++) {
    // L1 newest ... Ln oldest (one per day).
    await db.collection('unloading_feed').doc(_a).collection('loads').doc('L$i').set({
      'billNumber': 'B-$i',
      'lorryNumber': 'LM-$i',
      'date': _day(i - 1),
      'time': Timestamp.fromDate(DateTime.now().subtract(Duration(days: i - 1))),
      'unloadingSiteId': _a,
      'unloadingSiteName': 'Site A',
      'sourceType': 'work_record',
    });
  }
  await db.collection('unloading_feed').doc(_b).collection('loads').doc('X1').set({
    'billNumber': 'B-OTHER',
    'lorryNumber': 'WP-9',
    'date': _day(0),
    'time': Timestamp.now(),
  });
  return db;
}

DocumentReference<Map<String, dynamic>> _ref(FirebaseFirestore db, String site, String id) =>
    db.collection('unloading_feed').doc(site).collection('loads').doc(id);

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

  Future<void> pumpViewer(
    WidgetTester tester,
    FirebaseFirestore db, {
    String uid = 'uidUna',
    List<String> sites = const [_a],
    Size size = const Size(1200, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: UnloadingSiteViewerScreen(
        name: 'Una',
        unloadingSiteIds: sites,
        firestoreOverride: db,
        currentUidOverride: uid,
      ),
    ));
    await settle(tester);
  }

  String serialOf(WidgetTester tester, String id) =>
      tester.widget<Text>(find.byKey(ValueKey('unloading-viewer-serial-$id'))).data!;

  String counts(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const ValueKey('unloading-viewer-counts'))).data!;

  group('helpers', () {
    test('mark payloads + who may mark', () {
      // Registers the fake FieldValue factory before FieldValue is used.
      FakeFirebaseFirestore();
      final on = feedReceivedUpdate(received: true, uid: 'u1', name: 'Una');
      expect(on.keys.toSet(), kFeedReceivedFields.toSet());
      expect(on['received'], isTrue);
      expect(on['receivedAt'], isA<FieldValue>());
      final off = feedReceivedUpdate(received: false, uid: 'u1', name: 'Una');
      expect(off, {'received': false, 'receivedAt': null, 'receivedByUid': null, 'receivedByName': null});

      expect(canMarkFeedArrival(role: 'unloading_site', siteId: _a, assignedSiteIds: [_a]), isTrue);
      expect(canMarkFeedArrival(role: 'unloading_site', siteId: _b, assignedSiteIds: [_a]), isFalse);
      expect(canMarkFeedArrival(role: 'admin', siteId: _b, assignedSiteIds: const []), isTrue);
      expect(canMarkFeedArrival(role: 'owner', siteId: _b, assignedSiteIds: const []), isTrue);
      for (final r in ['management', 'supervisor', 'driver', null]) {
        expect(canMarkFeedArrival(role: r, siteId: _a, assignedSiteIds: [_a]), isFalse, reason: '$r');
      }
    });
  });

  group('feed rewrites keep the marks', () {
    test('save-path merge, complete, rebuild and fix missing preserve received*', () async {
      final db = await _fixture();
      await setFeedLoadReceived(ref: _ref(db, _a, 'L1'), received: true, uid: 'uidUna', name: 'Una');
      Future<void> expectMarked(String why) async {
        final d = (await _ref(db, _a, 'L1').get()).data()!;
        expect(d['received'], isTrue, reason: why);
        expect(d['receivedByUid'], 'uidUna', reason: why);
        expect(d['receivedByName'], 'Una', reason: why);
        expect(d['receivedAt'], isA<Timestamp>(), reason: why);
      }

      await expectMarked('after tick');

      // Edit / complete / GPS auto-complete (same site): queued + merged.
      final rec = db.collection('daily_sessions').doc('s').collection('work_records').doc('L1');
      await rec.set({
        'isLoadingCategory': true,
        'billNumber': 'B-1-EDIT',
        'truckNumber': 'LM-1',
        'date': _day(0),
        'unloadingSiteName': 'Site A',
        'unloadingSiteId': _a,
      });
      final batch = db.batch();
      await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: 'L1',
        oldSiteId: _a,
        pickedSiteId: _a,
        unloadingSiteName: 'Site A',
        billNumber: 'B-1-EDIT',
        lorryNumber: 'LM-1',
        date: _day(0),
        time: Timestamp.now(),
        sourceType: 'work_record',
        sourceRef: rec,
        db: db,
      );
      batch.update(rec, {'isCompleted': true});
      await commitWithUnloadingFeed(batch, db: db);
      expect((await _ref(db, _a, 'L1').get())['billNumber'], 'B-1-EDIT');
      await expectMarked('after edit / complete');

      // Rebuild.
      final now = DateTime.now();
      await rebuildUnloadingFeed(db: db, start: now, end: now);
      await expectMarked('after rebuild');

      // Fix missing only creates missing docs and merges — existing marked
      // doc untouched.
      final c = await runUnloadingFeedCheck(db: db, siteId: _a, start: now, end: now);
      expect(c.receivedCount, 1);
      await fixMissingUnloadingFeed(db: db, check: c);
      await expectMarked('after fix missing');
    });
  });

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';

    testWidgets('serials 1..N with page offset, follow sort; total header ($label)', (tester) async {
      final db = await _fixture(loadsA: 30);
      await pumpViewer(tester, db, size: size);
      expect(tester.takeException(), isNull);
      expect(counts(tester), 'Total loads: 30 · Received 0 / 30');
      expect(serialOf(tester, 'L1'), '1');
      expect(serialOf(tester, 'L25'), '25');
      expect(find.byKey(const ValueKey('unloading-viewer-serial-L26')), findsNothing);

      final next = find.byIcon(Icons.chevron_right);
      await tester.ensureVisible(next);
      await tester.tap(next);
      await settle(tester, 2);
      expect(serialOf(tester, 'L26'), '26');
      expect(serialOf(tester, 'L30'), '30');

      await tester.tap(find.byKey(const ValueKey('unloading-viewer-sort')));
      await settle(tester, 2);
      // Sort change resets to page 1; oldest (L30) is now No. 1.
      expect(serialOf(tester, 'L30'), '1');
      expect(serialOf(tester, 'L6'), '25');
      expect(tester.takeException(), isNull);
    });

    testWidgets('tick / untick: merge write, caption, filters, counter ($label)', (tester) async {
      final db = await _fixture();
      await pumpViewer(tester, db, size: size);
      final before = (await _ref(db, _a, 'L2').get()).data()!;

      final box = find.byKey(const ValueKey('unloading-viewer-received-L2'));
      await tester.ensureVisible(box);
      // Double-tap guard: a double tap must cause no more feed events than
      // a single tap does (the fake may emit more than one snapshot per
      // write, so compare against a single-tap baseline on another row).
      Future<int> receivedEvents(String id, Future<void> Function() act) async {
        final events = <bool?>[];
        final sub = _ref(db, _a, id).snapshots().listen((d) => events.add(d.data()?['received'] as bool?));
        await tester.pump();
        await act();
        await settle(tester, 4);
        unawaited(sub.cancel());
        return events.where((e) => e == true).length;
      }

      final box3 = find.byKey(const ValueKey('unloading-viewer-received-L3'));
      await tester.ensureVisible(box3);
      final single = await receivedEvents('L3', () => tester.tap(box3));
      await tester.ensureVisible(box);
      final double = await receivedEvents('L2', () async {
        await tester.tap(box);
        await tester.tap(box, warnIfMissed: false);
      });
      expect(single, greaterThan(0));
      expect(double, single);
      // Untick L3 again so the rest of the test sees one received load
      // (after the real-time double-tap cooldown).
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 700)));
      await tester.ensureVisible(box3);
      await tester.tap(box3);
      await settle(tester, 4);

      final after = (await _ref(db, _a, 'L2').get()).data()!;
      expect(after['received'], isTrue);
      expect(after['receivedByUid'], 'uidUna');
      expect(after['receivedByName'], 'Una');
      expect(after['receivedAt'], isA<Timestamp>());
      for (final k in before.keys) {
        expect(after[k], before[k], reason: k);
      }
      expect(tester.widget<Checkbox>(box).value, isTrue);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('unloading-viewer-received-caption-L2'))).data,
        contains('Received ✓'),
      );
      expect(counts(tester), 'Total loads: 3 · Received 1 / 3');

      await tester.tap(find.byKey(const ValueKey('unloading-viewer-filter-received')));
      await settle(tester, 2);
      expect(find.byKey(const ValueKey('unloading-viewer-serial-L2')), findsOneWidget);
      expect(find.byKey(const ValueKey('unloading-viewer-serial-L1')), findsNothing);
      expect(serialOf(tester, 'L2'), '1');
      await tester.tap(find.byKey(const ValueKey('unloading-viewer-filter-not_received')));
      await settle(tester, 2);
      expect(find.byKey(const ValueKey('unloading-viewer-serial-L2')), findsNothing);
      expect(serialOf(tester, 'L1'), '1');
      expect(serialOf(tester, 'L3'), '2');
      await tester.tap(find.byKey(const ValueKey('unloading-viewer-filter-all')));
      await settle(tester, 2);

      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 700)));
      await tester.ensureVisible(box);
      await tester.tap(box);
      await settle(tester, 4);
      final cleared = (await _ref(db, _a, 'L2').get()).data()!;
      expect(cleared['received'], isFalse);
      expect(cleared['receivedAt'], isNull);
      expect(cleared['receivedByUid'], isNull);
      expect(cleared['receivedByName'], isNull);
      expect(counts(tester), 'Total loads: 3 · Received 0 / 3');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('read-only role: no checkbox, only a status icon', (tester) async {
    final db = await _fixture();
    await setFeedLoadReceived(ref: _ref(db, _a, 'L1'), received: true, uid: 'uidUna', name: 'Una');
    await pumpViewer(tester, db, uid: 'uidMgmt');
    expect(find.byType(Checkbox), findsNothing);
    expect(find.byKey(const ValueKey('unloading-viewer-received-ro-L1')), findsOneWidget);
    expect(find.byKey(const ValueKey('unloading-viewer-received-caption-L1')), findsOneWidget);
  });

  testWidgets('site A user cannot mark a site B load', (tester) async {
    final db = await _fixture();
    // Screen given A + B, but the account's own users doc assigns only A
    // (the same list the rules check): B rows are read-only.
    await pumpViewer(tester, db, sites: const [_a, _b]);
    expect(find.byKey(const ValueKey('unloading-viewer-received-L1')), findsOneWidget);
    expect(find.byKey(const ValueKey('unloading-viewer-received-X1')), findsNothing);
    expect(find.byKey(const ValueKey('unloading-viewer-received-ro-X1')), findsOneWidget);
  });

  testWidgets('admin may mark any site', (tester) async {
    final db = await _fixture();
    await pumpViewer(tester, db, uid: 'uidAdmin', sites: const [_a, _b]);
    expect(find.byKey(const ValueKey('unloading-viewer-received-X1')), findsOneWidget);
  });

  test('permission-denied message text', () {
    expect(
      feedMarkErrorMessage(FirebaseException(plugin: 'cloud_firestore', code: 'permission-denied')),
      startsWith('Permission denied'),
    );
    expect(feedMarkErrorMessage(FirebaseException(plugin: 'x', code: 'unavailable')),
        'Could not save: unavailable');
  });

  testWidgets('failed write -> error SnackBar, nothing ticked', (tester) async {
    final db = await _fixture();
    await pumpViewer(tester, db);
    final box = find.byKey(const ValueKey('unloading-viewer-received-L3'));
    // Doc removed right before the tap (no pump): update() fails.
    await _ref(db, _a, 'L3').delete();
    await tester.tap(box);
    await settle(tester, 4);
    expect(find.byKey(const ValueKey('unloading-viewer-mark-error')), findsOneWidget);
    expect((await _ref(db, _a, 'L3').get()).exists, isFalse);
  });
}
