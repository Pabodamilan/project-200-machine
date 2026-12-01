// Self-healing unloading feed (auto sync: flagged failures + last-7-days
// missing loads, idempotent, marks preserved, throttled, role-gated), the
// "N loads not in feed" badge, and the admin "Unloading Received" page
// (all sites / site / dates / status / search, summary, columns, delay,
// export, access, 390 / 1200 px).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';
import 'package:project_200_machine/widgets/data_table_view.dart';
import 'package:project_200_machine/widgets/table_export.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _day(int daysAgo) => unloadingFeedDateKey(DateTime.now().subtract(Duration(days: daysAgo)));

CollectionReference<Map<String, dynamic>> _recs(FirebaseFirestore db) =>
    db.collection('daily_sessions').doc('s1').collection('work_records');

DocumentReference<Map<String, dynamic>> _feed(FirebaseFirestore db, String site, String id) =>
    db.collection('unloading_feed').doc(site).collection('loads').doc(id);

Future<FakeFirebaseFirestore> _base() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin Alice', 'role': 'admin'});
  await db.collection('users').doc('uidOwner').set({'name': 'Owner Olu', 'role': 'owner'});
  await db.collection('users').doc('uidSup').set({'name': 'Sup Sam', 'role': 'supervisor'});
  for (final (id, name) in [('sA', 'Site A'), ('sB', 'Site B'), ('sC', 'Site C')]) {
    await db.collection('sites').doc(id).set({'name': name, 'canBeUnloadingSite': true});
  }
  return db;
}

// Feed batch always fails (simulated rules rejection); record batch is real.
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

// ignore: subtype_of_sealed_class
class _FailingBatch implements WriteBatch {
  @override
  void set<T>(DocumentReference<T> document, T data, [SetOptions? options]) {}
  @override
  void delete(DocumentReference document) {}
  @override
  Future<void> commit() async =>
      throw FirebaseException(plugin: 'cloud_firestore', code: 'permission-denied');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    unloadingFeedAutoSyncStatus.value = null;
  });

  group('auto sync', () {
    test('new load reaches the feed on save (no rebuild)', () async {
      final db = await _base();
      final ref = _recs(db).doc();
      final batch = db.batch();
      final id = await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: ref.id,
        oldSiteId: null,
        unloadingSiteName: 'site a',
        billNumber: 'NEW',
        lorryNumber: 'LM-1',
        date: _day(0),
        time: Timestamp.now(),
        sourceType: 'work_record',
        sourceRef: ref,
        db: db,
      );
      batch.set(ref, {'isLoadingCategory': true, 'billNumber': 'NEW', 'date': _day(0), 'unloadingSiteId': id});
      await commitWithUnloadingFeed(batch, db: db);
      expect((await _feed(db, 'sA', ref.id).get())['billNumber'], 'NEW');
    });

    test('feed write fails -> flag; auto sync copies it and clears the flag', () async {
      final db = await _base();
      final ref = _recs(db).doc('f1');
      final batch = db.batch();
      await reconcileUnloadingFeedEntry(
        batch: batch,
        recordId: 'f1',
        oldSiteId: null,
        unloadingSiteName: 'Site A',
        billNumber: 'F1',
        lorryNumber: 'LM-1',
        date: _day(0),
        time: Timestamp.now(),
        sourceType: 'work_record',
        sourceRef: ref,
        db: db,
      );
      batch.set(ref, {
        'isLoadingCategory': true,
        'billNumber': 'F1',
        'truckNumber': 'LM-1',
        'date': _day(0),
        'unloadingSiteName': 'Site A',
      });
      await commitWithUnloadingFeed(batch, db: _FeedFailingFirestore(db));
      expect((await ref.get())['unloadingFeedSyncError'], 'permission-denied');
      expect((await _feed(db, 'sA', 'f1').get()).exists, isFalse);

      // Supervisor mode (cannot read the feed): flagged loads only.
      final r = await autoReconcileUnloadingFeed(db: db, fullCheck: false);
      expect(r.repaired, 1);
      expect(r.flagsCleared, 1);
      expect((await _feed(db, 'sA', 'f1').get())['billNumber'], 'F1');
      final rec = (await ref.get()).data()!;
      expect(rec.containsKey('unloadingFeedSyncError'), isFalse);
      expect(rec['unloadingSiteId'], 'sA');
    });

    test('missing loads in last 7 days copied; existing doc + mark untouched; 2nd run 0', () async {
      final db = await _base();
      Future<void> rec(String id, int daysAgo, String loc) => _recs(db).doc(id).set({
            'isLoadingCategory': true,
            'billNumber': 'B-$id',
            'truckNumber': 'LM-$id',
            'date': _day(daysAgo),
            'unloadingSiteName': loc,
          });
      await rec('m1', 0, 'Site A');
      await rec('m2', 3, 'site b');
      await rec('old', 10, 'Site A'); // outside the window
      await rec('noloc', 1, 'Nowhere'); // location matches no site
      await rec('ok', 1, 'Site A');
      await _feed(db, 'sA', 'ok').set({'billNumber': 'ORIGINAL', 'date': _day(1)});
      await setFeedLoadReceived(ref: _feed(db, 'sA', 'ok'), received: true, uid: 'u', name: 'Una');
      final before = (await _feed(db, 'sA', 'ok').get()).data()!;

      final r1 = await autoReconcileUnloadingFeed(db: db, fullCheck: true);
      expect(r1.scanned, 4); // m1 m2 noloc ok
      expect(r1.repaired, 2);
      expect(r1.notInFeed, 1);
      expect((await _feed(db, 'sA', 'm1').get()).exists, isTrue);
      expect((await _feed(db, 'sB', 'm2').get()).exists, isTrue);
      expect((await _feed(db, 'sA', 'old').get()).exists, isFalse);
      expect((await _feed(db, 'sA', 'ok').get()).data(), before);

      final r2 = await autoReconcileUnloadingFeed(db: db, fullCheck: true);
      expect(r2.repaired, 0);
      expect(r2.notInFeed, 1);
    });

    test('throttle (15 min, persisted) and role gate', () async {
      final db = await _base();
      final t0 = DateTime(2026, 12, 1, 10);
      expect(await maybeRunUnloadingFeedAutoSync(role: 'driver', db: db, now: t0), isNull);
      expect(await maybeRunUnloadingFeedAutoSync(role: 'unloading_site', db: db, now: t0), isNull);
      final first = await maybeRunUnloadingFeedAutoSync(role: 'admin', db: db, now: t0);
      expect(first, isNotNull);
      expect(first!.fullCheck, isTrue);
      expect(await maybeRunUnloadingFeedAutoSync(role: 'admin', db: db, now: t0.add(const Duration(minutes: 10))),
          isNull);
      final later = await maybeRunUnloadingFeedAutoSync(
          role: 'supervisor', db: db, now: t0.add(const Duration(minutes: 16)));
      expect(later, isNotNull);
      expect(later!.fullCheck, isFalse);
      // Persisted for the caption across restarts.
      unloadingFeedAutoSyncStatus.value = null;
      final loaded = await loadLastUnloadingFeedAutoSync();
      expect(loaded!.at, t0.add(const Duration(minutes: 16)));
      expect(loaded.caption(), startsWith('Auto sync: last run'));
    });

    testWidgets('health badge shows "N loads not in feed" and hides at 0', (tester) async {
      unloadingFeedAutoSyncStatus.value = UnloadingFeedAutoSyncResult(
        at: DateTime(2026, 12, 1, 9, 30),
        fullCheck: true,
        scanned: 10,
        repaired: 2,
        flagsCleared: 0,
        notInFeed: 3,
      );
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: Column(children: [UnloadingFeedHealthBadge(), UnloadingFeedAutoSyncCaption()])),
      ));
      await tester.pump();
      expect(find.text('3 loads not in feed'), findsOneWidget);
      expect(find.text('Auto sync: last run 2026-12-01 09:30, repaired 2, 3 not in feed'), findsOneWidget);
      unloadingFeedAutoSyncStatus.value = UnloadingFeedAutoSyncResult(
        at: DateTime(2026, 12, 1, 9, 45),
        fullCheck: true,
        scanned: 10,
        repaired: 0,
        flagsCleared: 0,
        notInFeed: 0,
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('unloading-feed-health-badge')), findsNothing);
    });
  });

  group('Unloading Received', () {
    // 3 sites, 12 loads in range (5 received), 2 more outside the range.
    Future<FakeFirebaseFirestore> fixture() async {
      final db = await _base();
      final now = DateTime.now();
      var n = 0;
      for (final site in ['sA', 'sB', 'sC']) {
        for (var i = 0; i < 4; i++) {
          n++;
          final id = 'L$n';
          final loadedAt = now.subtract(Duration(days: i, hours: 2));
          await _recs(db).doc(id).set({
            'isLoadingCategory': true,
            'date': unloadingFeedDateKey(loadedAt),
            'siteName': 'Quarry $site',
            'loadStartedAt': Timestamp.fromDate(loadedAt),
          });
          await _feed(db, site, id).set({
            'billNumber': 'B-$n',
            'lorryNumber': 'LM-${1000 + n}',
            'date': unloadingFeedDateKey(loadedAt),
            'time': Timestamp.fromDate(loadedAt),
            'unloadingSiteId': site,
          });
          if (n <= 5) {
            await _feed(db, site, id).update({
              'received': true,
              'receivedAt': Timestamp.fromDate(loadedAt.add(const Duration(hours: 1, minutes: 20))),
              'receivedByUid': 'u',
              'receivedByName': 'Una',
            });
          }
        }
      }
      for (final id in ['OLD1', 'OLD2']) {
        await _feed(db, 'sA', id).set({'billNumber': id, 'date': _day(30)});
      }
      return db;
    }

    DateTime weekAgo() => DateTime.now().subtract(const Duration(days: 6));

    test('all sites, site, status, search, summary, columns, delay', () async {
      final db = await fixture();
      final all = await loadUnloadingReceivedRows(db: db, start: weekAgo(), end: DateTime.now());
      expect(all.siteErrors, isEmpty);
      expect(all.rows.length, 12);
      expect(all.rows.map((r) => r.serial), List.generate(12, (i) => i + 1));
      final s = UnloadingReceivedSummary.of(all.rows);
      expect((s.total, s.received, s.notReceived, s.percent), (12, 5, 7, '42%'));

      final onlyA = await loadUnloadingReceivedRows(
          db: db, start: weekAgo(), end: DateTime.now(), siteIds: ['sA']);
      expect(onlyA.rows.length, 4);
      expect(onlyA.rows.every((r) => r.siteName == 'Site A'), isTrue);

      final narrow = await loadUnloadingReceivedRows(
          db: db, start: DateTime.now(), end: DateTime.now());
      expect(narrow.rows.length, 3); // i == 0 at each site

      expect(filterUnloadingReceived(all.rows, status: 'received').length, 5);
      expect(filterUnloadingReceived(all.rows, status: 'not_received').length, 7);
      final byBill = filterUnloadingReceived(all.rows, query: 'b-7');
      expect(byBill.single.billNumber, 'B-7');
      expect(byBill.single.serial, 1);
      expect(filterUnloadingReceived(all.rows, query: 'lm 1003').single.billNumber, 'B-3');

      final r1 = all.rows.firstWhere((r) => r.billNumber == 'B-1');
      expect(r1.loadingSite, 'Quarry sA');
      expect(r1.receivedBy, 'Una');
      expect(formatUnloadingDelay(r1.delay), '1h 20m');
      final r9 = all.rows.firstWhere((r) => r.billNumber == 'B-9');
      expect(formatUnloadingDelay(r9.delay), '-');
      expect(formatUnloadingDelay(const Duration(minutes: 45)), '45m');
      expect(formatUnloadingDelay(const Duration(days: 2, hours: 3)), '2d 3h');

      expect(unloadingReceivedColumns().map((c) => c.label), [
        'No.',
        'Bill number',
        'Date',
        'Loaded time',
        'Truck / lorry',
        'Loading site',
        'Unloading site',
        'Received',
        'Received at',
        'Received by',
        'Delay',
      ]);
    });

    test('export: PDF bytes + header with filters', () async {
      final db = await fixture();
      final all = await loadUnloadingReceivedRows(db: db, start: weekAgo(), end: DateTime.now());
      final rows = filterUnloadingReceived(all.rows, status: 'received');
      final export = buildTableExport<UnloadingReceivedRow>(
        title: 'Unloading Received',
        columns: unloadingReceivedColumns(),
        rows: rows,
        generatedBy: 'Admin Alice',
        filters: unloadingReceivedExportFilters(
            site: 'All sites', dateRange: '2026-11-25 - 2026-12-01', status: 'received', search: ''),
        extraHeaderLines: const ['Unloading site: All sites'],
        timeZoneLabel: 'Asia/Colombo',
      );
      final header = export.headerLines.join('\n');
      expect(header, contains('Unloading Received'));
      expect(header, contains('Unloading site: All sites'));
      expect(header, contains('Generated by: Admin Alice'));
      expect(header, contains('Status: Received'));
      expect(header, contains('Rows: 5'));
      final bytes = await renderTableExportPdf(export);
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
    });

    for (final size in [const Size(390, 844), const Size(1200, 900)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('page: admin sees summary + table, status filter ($label)', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final db = await fixture();
        await tester.pumpWidget(MaterialApp(
          theme: AppTheme.light(),
          home: UnloadingReceivedScreen(firestoreOverride: db, currentUidOverride: 'uidOwner'),
        ));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 200));
        }
        expect(tester.takeException(), isNull);
        Text inCard(String key) => tester.widget<Text>(find.descendant(
              of: find.byKey(ValueKey('unloading-received-summary-$key')),
              matching: find.byType(Text),
            ).last);
        expect(inCard('total').data, '12');
        expect(inCard('received').data, '5');
        expect(inCard('not-received').data, '7');
        expect(inCard('percent').data, '42%');
        final table = tester.widget<DataTableView<UnloadingReceivedRow>>(
            find.byKey(const ValueKey('unloading-received-table')));
        expect(table.rows.length, 12);
        expect(table.pageSize, 25);
        expect(table.pinnedColumns, 1);

        await tester.tap(find.byKey(const ValueKey('dtv-filter-not_received')));
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 200));
        }
        final filtered = tester.widget<DataTableView<UnloadingReceivedRow>>(
            find.byKey(const ValueKey('unloading-received-table')));
        expect(filtered.rows.length, 7);
        expect(filtered.rows.every((r) => !r.received), isTrue);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('supervisor has no access', (tester) async {
      final db = await fixture();
      await tester.pumpWidget(MaterialApp(
        home: UnloadingReceivedScreen(firestoreOverride: db, currentUidOverride: 'uidSup'),
      ));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.byKey(const ValueKey('unloading-received-no-access')), findsOneWidget);
      expect(find.byKey(const ValueKey('unloading-received-table')), findsNothing);
    });
  });
}
