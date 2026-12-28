// unloading_feed end to end: every load save path (company / private /
// manual report / supervisor create, edit, complete, delete) mirrors into
// unloading_feed/{siteId}/loads via the ONE shared helper, for GPS and
// non-GPS trucks alike; site names match across case / spacing; duplicate
// names warn; a feed failure never fails the real save but is flagged;
// Rebuild counts + reasons; Unloading Feed Check counts, missing list and an
// idempotent Fix missing; the viewer shows feed docs with string and
// Timestamp dates.
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

const _kelani = 'siteKelani';
const _biya = 'siteBiya';

String _today() => unloadingFeedDateKey(DateTime.now());

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
  await db.collection('users').doc('uidSup').set({'name': 'Sup', 'role': 'supervisor'});
  await db.collection('sites').doc(_kelani).set({'name': 'Kelani Yard', 'canBeUnloadingSite': true});
  await db.collection('sites').doc(_biya).set({'name': 'Biyagama Dump', 'canBeUnloadingSite': true});
  await db.collection('sites').doc('quarry').set({'name': 'Quarry A', 'canBeUnloadingSite': false});
  await db.collection('trucks').doc('tGps').set({'truckNumber': 'LM-6435', 'gpsDeviceId': '9210188280'});
  await db.collection('trucks').doc('tNoGps').set({'truckNumber': 'WP-1111'});
  await db.collection('daily_sessions').doc('sess1').set({'supervisorUid': 'uidSup'});
  return db;
}

CollectionReference<Map<String, dynamic>> _records(FirebaseFirestore db) =>
    db.collection('daily_sessions').doc('sess1').collection('work_records');

Future<DocumentSnapshot<Map<String, dynamic>>> _feed(FirebaseFirestore db, String site, String id) =>
    db.collection('unloading_feed').doc(site).collection('loads').doc(id).get();

// Same shape as WorkSessionScreen._startNewWork: queue the feed on the
// batch, set the record, commit through commitWithUnloadingFeed.
Future<DocumentReference<Map<String, dynamic>>> _supervisorCreate(
  FirebaseFirestore db, {
  required String truck,
  required String bill,
  required String site,
  String loadType = 'company',
}) async {
  final ref = _records(db).doc();
  final batch = db.batch();
  final siteId = await reconcileUnloadingFeedEntry(
    batch: batch,
    recordId: ref.id,
    oldSiteId: null,
    unloadingSiteName: site,
    billNumber: bill,
    lorryNumber: truck,
    date: _today(),
    time: Timestamp.now(),
    sourceType: 'work_record',
    sourceRef: ref,
    db: db,
  );
  batch.set(ref, {
    'isLoadingCategory': true,
    'truckNumber': truck,
    'billNumber': bill,
    'unloadingSiteName': site,
    'unloadingSiteId': ?siteId,
    'loadType': loadType,
    'date': _today(),
    'createdAt': Timestamp.now(),
  });
  await commitWithUnloadingFeed(batch, db: db);
  return ref;
}

// Feed batch that always fails (simulates a rules rejection on
// unloading_feed) while the real record batch goes to the fake normally.
class _FeedFailingFirestore implements FirebaseFirestore {
  final FirebaseFirestore inner;
  _FeedFailingFirestore(this.inner);
  @override
  WriteBatch batch() => _FailingBatch();
  @override
  CollectionReference<Map<String, dynamic>> collection(String path) => inner.collection(path);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Test-only fake; WriteBatch is never subclassed in lib/.
// ignore: subtype_of_sealed_class
class _FailingBatch implements WriteBatch {
  @override
  void set<T>(DocumentReference<T> document, T data, [SetOptions? options]) {}
  @override
  void delete(DocumentReference document) {}
  @override
  Future<void> commit() async => throw FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
        message: 'simulated',
      );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  group('site resolution', () {
    final sites = [
      (id: 'a1', data: <String, dynamic>{'name': 'Kelani Yard'}),
      (id: 'b2', data: <String, dynamic>{'name': 'Dup Site', 'canBeUnloadingSite': true}),
      (id: 'c3', data: <String, dynamic>{'name': 'dup  site ', 'canBeUnloadingSite': true}),
      (id: 'd4', data: <String, dynamic>{'name': 'Mixed', 'canBeUnloadingSite': false}),
      (id: 'e5', data: <String, dynamic>{'name': 'MIXED'}),
    ];
    test('case / trim / inner spaces match', () {
      for (final n in ['Kelani Yard', ' kelani yard ', 'KELANI   YARD']) {
        expect(resolveUnloadingSiteByName(n, sites).siteId, 'a1', reason: n);
      }
      expect(resolveUnloadingSiteByName('', sites).reason, 'no_site_name');
      expect(resolveUnloadingSiteByName('Nowhere', sites).reason, 'site_not_found');
    });
    test('duplicates: flagged, highest id; unloading-capable wins', () {
      final d = resolveUnloadingSiteByName('Dup Site', sites);
      expect(d.reason, 'duplicate_name');
      expect(d.siteId, 'c3');
      expect(d.candidateIds, ['b2', 'c3']);
      final m = resolveUnloadingSiteByName('mixed', sites);
      expect(m.reason, 'ok');
      expect(m.siteId, 'e5');
    });
    test('feed date key', () {
      expect(unloadingFeedDateKey('2026-11-30'), '2026-11-30');
      expect(unloadingFeedDateKey('2026-1-5'), '2026-01-05');
      expect(unloadingFeedDateKey(DateTime(2026, 2, 3, 10)), '2026-02-03');
      final ts = Timestamp.fromDate(DateTime(2026, 4, 9, 12));
      expect(unloadingFeedDateKey(ts), '2026-04-09');
      expect(unloadingFeedDateKey(ts.toString()), '2026-04-09');
    });
  });

  group('save paths -> feed', () {
    test('company GPS + non-GPS, private, manual: all mirrored', () async {
      final db = await _fixture();
      final gps = await _supervisorCreate(db, truck: 'LM-6435', bill: 'B1', site: 'Kelani Yard');
      final noGps = await _supervisorCreate(db, truck: 'WP-1111', bill: 'B2', site: ' kelani YARD ');
      final private = await _supervisorCreate(
          db, truck: 'WP-1111', bill: 'B3', site: 'Kelani Yard', loadType: 'private');

      final manualRef = db.collection('manual_site_reports').doc();
      final batch = db.batch();
      await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: manualRef.id,
        oldSiteId: null,
        unloadingSiteName: 'Kelani Yard',
        billNumber: 'M1',
        lorryNumber: 'XX-9',
        date: _today(),
        time: Timestamp.now(),
        sourceType: 'manual_report',
        sourceRef: manualRef,
        db: db,
      );
      batch.set(manualRef, {'billNumber': 'M1', 'date': _today(), 'isManualEntry': true});
      await commitWithUnloadingFeed(batch, db: db);

      for (final (ref, bill) in [(gps, 'B1'), (noGps, 'B2'), (private, 'B3'), (manualRef, 'M1')]) {
        final f = await _feed(db, _kelani, ref.id);
        expect(f.exists, isTrue, reason: bill);
        expect(f['billNumber'], bill);
        expect(f['date'], _today());
        expect(f['unloadingSiteId'], _kelani);
      }
      expect((await gps.get())['unloadingSiteId'], _kelani);
    });

    test('edit moves the feed doc, complete refreshes it, delete removes it', () async {
      final db = await _fixture();
      final ref = await _supervisorCreate(db, truck: 'WP-1111', bill: 'B9', site: 'Kelani Yard');

      // Edit (report Edit dialog shape): site Kelani -> Biyagama.
      var batch = db.batch();
      final newId = await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: ref.id,
        oldSiteId: _kelani,
        unloadingSiteName: 'Biyagama Dump',
        billNumber: 'B9-EDIT',
        lorryNumber: 'WP-1111',
        date: _today(),
        time: Timestamp.now(),
        sourceType: 'work_record',
        sourceRef: ref,
        db: db,
      );
      batch.update(ref, {'unloadingSiteName': 'Biyagama Dump', 'unloadingSiteId': newId});
      await commitWithUnloadingFeed(batch, db: db);
      expect((await _feed(db, _kelani, ref.id)).exists, isFalse);
      expect((await _feed(db, _biya, ref.id))['billNumber'], 'B9-EDIT');

      // Complete (same site): still exactly one doc.
      batch = db.batch();
      await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: ref.id,
        oldSiteId: _biya,
        pickedSiteId: _biya,
        unloadingSiteName: 'Biyagama Dump',
        billNumber: 'B9-EDIT',
        lorryNumber: 'WP-1111',
        date: _today(),
        time: Timestamp.now(),
        sourceType: 'work_record',
        sourceRef: ref,
        db: db,
      );
      batch.update(ref, {'isCompleted': true});
      await commitWithUnloadingFeed(batch, db: db);
      expect((await _feed(db, _biya, ref.id)).exists, isTrue);

      // Delete.
      batch = db.batch();
      stageUnloadingFeedDelete(batch: batch, siteId: _biya, recordId: ref.id);
      batch.delete(ref);
      await commitWithUnloadingFeed(batch, db: db);
      expect((await _feed(db, _biya, ref.id)).exists, isFalse);
      expect((await ref.get()).exists, isFalse);
    });

    test('feed write rejected: real save still succeeds, failure flagged', () async {
      final db = await _fixture();
      final failing = _FeedFailingFirestore(db);
      final ref = _records(db).doc();
      final batch = db.batch();
      await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: ref.id,
        oldSiteId: null,
        unloadingSiteName: 'Kelani Yard',
        billNumber: 'F1',
        lorryNumber: 'WP-1111',
        date: _today(),
        time: Timestamp.now(),
        sourceType: 'work_record',
        sourceRef: ref,
        db: db,
      );
      batch.set(ref, {'billNumber': 'F1', 'isLoadingCategory': true, 'date': _today()});
      await commitWithUnloadingFeed(batch, db: failing); // must not throw
      final rec = await ref.get();
      expect(rec['billNumber'], 'F1');
      expect(rec['unloadingFeedSyncError'], 'permission-denied');
      expect((await _feed(db, _kelani, ref.id)).exists, isFalse);
      expect(unloadingFeedSyncFailures.value.first, contains('permission-denied'));
    });

    test('every save / edit / complete / delete path in lib/ commits through the shared helper', () {
      final src = File('lib/main.dart').readAsStringSync();
      final callRe = RegExp(r'(?<![\w.])(reconcileUnloadingFeedEntry|stageUnloadingFeedDelete)\(');
      final core = src.indexOf('// ---- Site resolution (ONE function');
      var calls = 0;
      for (final m in callRe.allMatches(src)) {
        if (m.start > core) break; // definitions / engine
        final callText = src.substring(m.start, src.indexOf(');', m.start));
        final bv = RegExp(r'batch:\s*(\w+),').firstMatch(callText)!.group(1)!;
        final rest = src.substring(m.end);
        final raw = rest.indexOf('$bv.commit()');
        // `commitWithUnloadingFeed(batch)` or `commitWithUnloadingFeed(batch, db: ...)`.
        final viaHelper = RegExp('commitWithUnloadingFeed\\(${RegExp.escape(bv)}[,)]')
                .firstMatch(rest)
                ?.start ??
            -1;
        expect(viaHelper, isNonNegative, reason: 'call at offset ${m.start}');
        expect(raw == -1 || viaHelper < raw, isTrue,
            reason: '$bv committed raw before the feed helper (offset ${m.start})');
        calls++;
      }
      // 4 report screens x (edit, add manual, delete, mark completed) +
      // supervisor create (typed number; and automatic bill number, whose
      // feed entry is queued after the number transaction) + complete +
      // GPS auto-complete + Site Reports "Change date" (changeSiteReportDate).
      expect(calls, 21);
    });
  });

  group('rebuild + feed check', () {
    Future<FakeFirebaseFirestore> legacy() async {
      final db = await _fixture();
      await db.collection('sites').doc('dupA').set({'name': 'Twin', 'canBeUnloadingSite': true});
      await db.collection('sites').doc('dupB').set({'name': 'twin ', 'canBeUnloadingSite': true});
      Future<void> rec(String id, Map<String, dynamic> d) =>
          _records(db).doc(id).set({'isLoadingCategory': true, 'date': _today(), ...d});
      await rec('r1', {'truckNumber': 'LM-6435', 'billNumber': 'B1', 'unloadingSiteName': 'Kelani Yard'});
      await rec('r2', {'truckNumber': 'WP-1111', 'billNumber': 'B2', 'unloadingSiteName': 'kelani yard'});
      await rec('r3', {'truckNumber': 'WP-1111', 'billNumber': 'B3', 'unloadingSiteName': ''});
      await rec('r4', {'truckNumber': 'WP-1111', 'billNumber': 'B4', 'unloadingSiteName': 'Unknown Place'});
      await rec('r5', {'truckNumber': 'WP-1111', 'billNumber': 'B5', 'unloadingSiteName': 'Twin'});
      await rec('r6', {
        'truckNumber': 'WP-1111',
        'billNumber': 'B6',
        'unloadingSiteName': 'Kelani Yard',
        'unloadingFeedSyncError': 'permission-denied',
      });
      await db.collection('manual_site_reports').doc('m1').set({
        'date': _today(),
        'billNumber': 'M1',
        'truckNumber': 'LM-6435',
        'unloadingSiteName': 'KELANI YARD',
        'isManualEntry': true,
      });
      // Already in the feed: r1 (must never be overwritten by Fix missing).
      await db.collection('unloading_feed').doc(_kelani).collection('loads').doc('r1').set({
        'billNumber': 'ORIGINAL',
        'date': _today(),
      });
      return db;
    }

    test('Rebuild: counts written / skipped with reasons / duplicate warnings', () async {
      final db = await legacy();
      final now = DateTime.now();
      final r = await rebuildUnloadingFeed(db: db, start: now, end: now);
      expect(r.scanned, 7);
      expect(r.written, 5); // r1 r2 r5 r6 m1
      expect(r.skipped, {'no_site_name': 1, 'site_not_found': 1});
      expect(r.duplicateWarned, 1);
      expect(r.summary(), contains('location not found: 1'));
      expect(r.summary(), contains('no unloading location: 1'));
      expect((await _feed(db, _kelani, 'm1')).exists, isTrue);
      expect((await _feed(db, 'dupB', 'r5')).exists, isTrue);
      final r6 = await _records(db).doc('r6').get();
      expect(r6.data()!.containsKey('unloadingFeedSyncError'), isFalse);
      expect(r6['unloadingSiteId'], _kelani);
    });

    test('Feed Check: GPS split, missing list + reasons, Fix missing idempotent', () async {
      final db = await legacy();
      final now = DateTime.now();
      var c = await runUnloadingFeedCheck(db: db, siteId: _kelani, start: now, end: now);
      expect(c.records, 4); // r1 r2 r6 m1
      expect(c.gpsRecords, 2); // r1 (LM-6435), m1 (LM-6435)
      expect(c.nonGpsRecords, 2);
      expect(c.feedDocs, 1);
      expect(c.inFeed, 1);
      expect(c.missing.map((m) => m.ref.id).toSet(), {'r2', 'r6', 'm1'});
      expect(c.missing.firstWhere((m) => m.ref.id == 'r6').reason, contains('permission-denied'));
      expect(c.missing.firstWhere((m) => m.ref.id == 'm1').gpsTruck, isTrue);

      final fix = await fixMissingUnloadingFeed(db: db, check: c);
      expect(fix.written, 3);
      expect((await _feed(db, _kelani, 'r1'))['billNumber'], 'ORIGINAL');
      expect((await _feed(db, _kelani, 'r2'))['billNumber'], 'B2');

      c = await runUnloadingFeedCheck(db: db, siteId: _kelani, start: now, end: now);
      expect(c.missing, isEmpty);
      expect(c.inFeed, 4);
      final again = await fixMissingUnloadingFeed(db: db, check: c);
      expect(again.written, 0);

      // Duplicate-name site: warning + not-fixable row pointing at the other id.
      final d = await runUnloadingFeedCheck(db: db, siteId: 'dupA', start: now, end: now);
      expect(d.duplicateSiteIds, ['dupB']);
      expect(d.missing.single.fixable, isFalse);
      expect(d.missing.single.reason, contains('dupB'));
    });
  });

  group('screens', () {
    Future<void> settle(WidgetTester tester, [int n = 8]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    for (final size in [const Size(390, 844), const Size(1200, 900)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('viewer shows feed docs with yyyy-MM-dd AND legacy stringified-Timestamp dates ($label)', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final db = await _fixture();
        // One site per date type: fake_cloud_firestore throws when a range
        // filter meets a field of the other type (real Firestore just
        // returns the docs of the matching type), so mixing both in one
        // site's feed can't be tested against the fake.
        await db.collection('unloading_feed').doc(_kelani).collection('loads').doc('s1').set(
            {'billNumber': 'STR-1', 'lorryNumber': 'WP-1111', 'date': _today(), 'time': Timestamp.now()});
        // Legacy feed doc whose date was written as a stringified Timestamp.
        await db.collection('unloading_feed').doc(_biya).collection('loads').doc('t1').set({
          'billNumber': 'TS-1',
          'lorryNumber': 'LM-6435',
          'date': Timestamp.fromDate(DateTime.now().subtract(const Duration(days: 1))).toString(),
          'time': Timestamp.now(),
        });
        await tester.pumpWidget(MaterialApp(
          theme: AppTheme.light(),
          home: UnloadingSiteViewerScreen(
            name: 'Una',
            unloadingSiteIds: const [_kelani, _biya],
            firestoreOverride: db,
          ),
        ));
        await settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.text('STR-1'), findsOneWidget);
        expect(find.text('TS-1'), findsOneWidget);
        expect(find.text(unloadingFeedDateKey(DateTime.now().subtract(const Duration(days: 1)))),
            findsOneWidget);
      });

      testWidgets('Unloading Feed Check screen: admin runs check + fix ($label)', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final db = await _fixture();
        await _records(db).doc('x1').set({
          'isLoadingCategory': true,
          'date': _today(),
          'truckNumber': 'WP-1111',
          'billNumber': 'X1',
          'unloadingSiteName': 'Kelani Yard',
        });
        await tester.pumpWidget(MaterialApp(
          theme: AppTheme.light(),
          home: UnloadingFeedCheckScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin'),
        ));
        await settle(tester);
        await tester.tap(find.byKey(const ValueKey('feed-check-site')));
        await settle(tester, 3);
        await tester.tap(find.text('Kelani Yard').last);
        await settle(tester, 3);
        await tester.tap(find.byKey(const ValueKey('feed-check-run')));
        await settle(tester);
        expect(tester.takeException(), isNull);
        final counts = tester.widget<Text>(find.byKey(const ValueKey('feed-check-counts'))).data!;
        expect(counts, contains('Loads in records: 1 (GPS trucks 0, non-GPS trucks 1)'));
        expect(counts, contains('Missing: 1'));
        expect(find.byKey(const ValueKey('feed-check-missing-x1')), findsOneWidget);
        // Loading-only site not offered.
        await tester.tap(find.byKey(const ValueKey('feed-check-fix')));
        await settle(tester);
        expect(tester.widget<Text>(find.byKey(const ValueKey('feed-check-status'))).data,
            'Fix missing: copied 1, skipped 0.');
        expect((await _feed(db, _kelani, 'x1')).exists, isTrue);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('Unloading Feed Check: supervisor gets no access', (tester) async {
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        home: UnloadingFeedCheckScreen(firestoreOverride: db, currentUidOverride: 'uidSup'),
      ));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('feed-check-no-access')), findsOneWidget);
      expect(find.byKey(const ValueKey('feed-check-run')), findsNothing);
    });
  });
}
