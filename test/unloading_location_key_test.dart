// The unloading feed is keyed ONLY by a load's Unloading Location
// (unloadingSiteName / its resolved unloadingSiteId) — never the loading
// site (siteName / siteId), GPS location or the truck's GPS device.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

const _a = 'siteA';
const _b = 'siteB';
const _loading = 'siteLoad';

String _today() => unloadingFeedDateKey(DateTime.now());

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('sites').doc(_a).set({'name': 'Site A', 'canBeUnloadingSite': true});
  await db.collection('sites').doc(_b).set({'name': 'Site B', 'canBeUnloadingSite': true});
  // A loading site whose name would match nothing on the unloading side.
  await db.collection('sites').doc(_loading).set({'name': 'Quarry Q', 'canBeUnloadingSite': false});
  await db.collection('sites').doc('dup1').set({'name': 'Twin Yard', 'canBeUnloadingSite': true});
  await db.collection('sites').doc('dup2').set({'name': 'TWIN  yard', 'canBeUnloadingSite': true});
  await db.collection('trucks').doc('g').set({'truckNumber': 'GP-1', 'gpsDeviceId': '123'});
  await db.collection('trucks').doc('n').set({'truckNumber': 'NG-1'});
  return db;
}

CollectionReference<Map<String, dynamic>> _recs(FirebaseFirestore db) =>
    db.collection('daily_sessions').doc('s1').collection('work_records');

Future<DocumentSnapshot<Map<String, dynamic>>> _feed(FirebaseFirestore db, String site, String id) =>
    db.collection('unloading_feed').doc(site).collection('loads').doc(id).get();

// Supervisor save shape: loading site = Quarry Q, Unloading Location = name.
Future<DocumentReference<Map<String, dynamic>>> _save(
  FirebaseFirestore db, {
  required String truck,
  required String bill,
  required String unloadingLocation,
}) async {
  final ref = _recs(db).doc();
  final batch = db.batch();
  final id = await reconcileUnloadingFeedEntry(
    batch: batch,
    recordId: ref.id,
    oldSiteId: null,
    unloadingSiteName: unloadingLocation,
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
    'siteName': 'Quarry Q',
    'siteId': _loading,
    'truckNumber': truck,
    'billNumber': bill,
    'unloadingSiteName': unloadingLocation,
    'unloadingSiteId': ?id,
    'date': _today(),
  });
  await commitWithUnloadingFeed(batch, db: db);
  return ref;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  test('Unloading Location A -> feed A; loading site / GPS truck make no difference', () async {
    final db = await _fixture();
    final gps = await _save(db, truck: 'GP-1', bill: 'G1', unloadingLocation: 'Site A');
    final noGps = await _save(db, truck: 'NG-1', bill: 'N1', unloadingLocation: 'Site A');
    for (final r in [gps, noGps]) {
      expect((await _feed(db, _a, r.id)).exists, isTrue);
      expect((await _feed(db, _loading, r.id)).exists, isFalse);
      expect((await r.get())['unloadingSiteId'], _a);
    }
  });

  test('edit Unloading Location A -> B moves the feed doc', () async {
    final db = await _fixture();
    final ref = await _save(db, truck: 'NG-1', bill: 'E1', unloadingLocation: 'Site A');
    final batch = db.batch();
    final newId = await reconcileUnloadingFeedEntry(
      batch: batch,
      recordId: ref.id,
      oldSiteId: _a,
      pickedSiteId: _b, // picked from the Unloading Site picker
      unloadingSiteName: 'Site B',
      billNumber: 'E1',
      lorryNumber: 'NG-1',
      date: _today(),
      time: Timestamp.now(),
      sourceType: 'work_record',
      sourceRef: ref,
      db: db,
    );
    batch.update(ref, {'unloadingSiteName': 'Site B', 'unloadingSiteId': newId});
    await commitWithUnloadingFeed(batch, db: db);
    expect((await _feed(db, _a, ref.id)).exists, isFalse);
    expect((await _feed(db, _b, ref.id)).exists, isTrue);
  });

  test('name variants match; duplicate name warns; stored id survives a rename', () {
    final sites = [
      (id: _a, data: <String, dynamic>{'name': 'Site A'}),
      (id: 'dup1', data: <String, dynamic>{'name': 'Twin Yard'}),
      (id: 'dup2', data: <String, dynamic>{'name': 'TWIN  yard'}),
    ];
    for (final n in ['site a', '  SITE   A ', 'Site A']) {
      expect(resolveLoadUnloadingSite({'unloadingSiteName': n}, sites).siteId, _a, reason: n);
    }
    final dup = resolveLoadUnloadingSite({'unloadingSiteName': 'twin yard'}, sites);
    expect(dup.isDuplicate, isTrue);
    expect(dup.candidateIds, ['dup1', 'dup2']);
    // Site A renamed -> the load's stored id still keys it to A.
    final renamed = [(id: _a, data: <String, dynamic>{'name': 'Site A (new name)'})];
    expect(
      resolveLoadUnloadingSite({'unloadingSiteName': 'Site A', 'unloadingSiteId': _a}, renamed).siteId,
      _a,
    );
    // A stale id (site deleted) falls back to the name.
    expect(
      resolveLoadUnloadingSite({'unloadingSiteName': 'Site A', 'unloadingSiteId': 'gone'}, sites).siteId,
      _a,
    );
    // Loading site fields are ignored.
    expect(
      resolveLoadUnloadingSite({'siteName': 'Site A', 'siteId': _a, 'unloadingSiteName': ''}, sites).reason,
      'no_site_name',
    );
  });

  test('Rebuild keeps a renamed site; Feed Check lists unlinked locations with reasons', () async {
    final db = await _fixture();
    Future<void> rec(String id, Map<String, dynamic> d) => _recs(db).doc(id).set({
          'isLoadingCategory': true,
          'date': _today(),
          'siteName': 'Site A', // loading site that happens to share a name — ignored
          'truckNumber': 'NG-1',
          ...d,
        });
    await rec('ok', {'billNumber': 'OK', 'unloadingSiteName': 'Site A'});
    await rec('none', {'billNumber': 'NONE', 'unloadingSiteName': ''});
    await rec('typo', {'billNumber': 'TYPO', 'unloadingSiteName': 'SITE  Z'});
    await rec('renamed', {'billNumber': 'REN', 'unloadingSiteName': 'Old A Name', 'unloadingSiteId': _a});
    final now = DateTime.now();

    final r = await rebuildUnloadingFeed(db: db, start: now, end: now);
    expect(r.written, 2); // ok + renamed (via stored id)
    expect(r.skipped, {'no_site_name': 1, 'site_not_found': 1});
    expect(r.summary(), contains('no unloading location: 1'));
    expect(r.summary(), contains('location not found: 1'));
    expect((await _feed(db, _a, 'renamed')).exists, isTrue);

    final c = await runUnloadingFeedCheck(db: db, siteId: _a, start: now, end: now);
    expect(c.records, 2);
    expect(c.missing, isEmpty);
    final reasons = {for (final u in c.unlinked) u.ref.id: u.reason};
    expect(reasons['none'], 'No unloading location');
    expect(reasons['typo'], "Unloading location not found: 'SITE  Z'");
    expect(c.unlinked.every((u) => !u.fixable), isTrue);
  });

  testWidgets('unloading user assigned to A sees only A loads (not B)', (tester) async {
    final db = await _fixture();
    await _save(db, truck: 'GP-1', bill: 'A-LOAD', unloadingLocation: 'Site A');
    await _save(db, truck: 'NG-1', bill: 'B-LOAD', unloadingLocation: 'site b');
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: UnloadingSiteViewerScreen(
        name: 'Una',
        unloadingSiteIds: const [_a],
        firestoreOverride: db,
      ),
    ));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('A-LOAD'), findsOneWidget);
    expect(find.text('B-LOAD'), findsNothing);
    expect(find.text('Site A'), findsOneWidget);
  });
}
