// A. QR-only switch per supervisor (users/{uid}.manualEntryAllowed)
// B. Automatic bill number (settings/loadingBills + counters/loadingBill_{year})
// C. Saved copy of every printed bill (loading_bills/{id}/prints) + the
//    Loading Bills screen.
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/admin_management.dart';
import 'package:project_200_machine/loading_bill.dart';
import 'package:project_200_machine/loading_bills_screen.dart';
import 'package:project_200_machine/main.dart'
    show ManageUsersScreen, NewWorkDialog, ReferenceCollectionCache, UserDirectory, kLoadingCategories, kOtherCategories,
        showQrBillNumberDialog;
import 'package:project_200_machine/receipt_printer.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakePrinter implements ReceiptPrinter {
  PrinterException? failWith;
  final sent = <(String, Uint8List)>[];
  @override
  bool get isSupported => true;
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<List<PrinterDevice>> pairedDevices() async => const [PrinterDevice('Qsprinter', 'AA:BB')];
  @override
  Future<void> printBytes(String address, Uint8List bytes) async {
    if (failWith != null) throw failWith!;
    sent.add((address, bytes));
  }
}

const kSettings = PrinterSettings(printerAddress: 'AA:BB', printerName: 'Qsprinter');

String ascii(Uint8List b) => String.fromCharCodes(b.where((c) => c >= 0x20 && c <= 0x7E || c == 0x0A));

Map<String, dynamic> load({String bill = '4711', String truck = 'LM-6435'}) => {
  'isLoadingCategory': true,
  'truckNumber': truck,
  'billNumber': bill,
  'category': 'EX-SOIL',
  'unloadingSiteName': 'KELANI YARD',
  'unloadingSiteId': 'u1',
};

Future<FakeFirebaseFirestore> seed({String role = 'supervisor', String uid = 'sup1', String bill = '4711'}) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc(uid).set({'name': 'Viewer', 'role': role});
  await db.collection('daily_sessions').doc('s1').set({'supervisorUid': 'sup1', 'date': '2026-12-24'});
  for (final r in ['r1', 'r2', 'r3']) {
    await db.collection('daily_sessions').doc('s1').collection('work_records').doc(r).set(load(bill: bill));
  }
  return db;
}

Widget billScreen(FakeFirebaseFirestore db, {String uid = 'sup1', String recordId = 'r1', FakePrinter? printer, bool web = false, Map<String, dynamic>? rec}) =>
    MaterialApp(
      home: LoadingBillScreen(
        sessionId: 's1',
        recordId: recordId,
        record: rec ?? load(),
        loadingSiteId: 'site1',
        loadingSiteName: 'SITE A',
        supervisorName: 'SUP ONE',
        firestoreOverride: db,
        currentUidOverride: uid,
        isWebOverride: web,
        printerOverride: printer ?? FakePrinter(),
        settingsLoader: () async => kSettings,
      ),
    );

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> tapKey(WidgetTester t, String key) async {
  final f = find.byKey(ValueKey(key));
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
}

Future<Map<String, dynamic>> bill(FakeFirebaseFirestore db, [String id = 's1_r1']) async =>
    (await db.collection('loading_bills').doc(id).get()).data()!;

Future<List<Map<String, dynamic>>> prints(FakeFirebaseFirestore db, [String id = 's1_r1']) async {
  final q = await db.collection('loading_bills').doc(id).collection('prints').orderBy('printNumber').get();
  return [for (final d in q.docs) d.data()];
}

Future<LoadingBill> issueBill(LoadingBillService s, String recordId,
        {bool auto = false, String number = '4711', DateTime? now, String sessionId = 's1', String supUid = 'sup1'}) =>
    s.issue(
      sessionId: sessionId, recordId: recordId, record: load(bill: number), billNumber: number,
      loadingSiteId: 'site1', loadingSiteName: 'SITE A', supervisorUid: supUid, supervisorName: 'SUP ONE',
      companyName: 'NODA CIVIMECH ENGINEERING (PVT) LTD', createdByUid: 'sup1', autoNumber: auto,
      now: now ?? DateTime(2026, 12, 24),
    );

// A transaction like real Firestore's: reads go to the database, writes
// are buffered and applied at commit; if a read doc changed meanwhile the
// whole handler runs again (retry).
class _BufferedTx implements Transaction {
  final FakeFirebaseFirestore db;
  final reads = <String, Map<String, dynamic>?>{};
  final writes = <(DocumentReference<Map<String, dynamic>>, Map<String, dynamic>, bool)>[];
  _BufferedTx(this.db);

  @override
  Future<DocumentSnapshot<T>> get<T extends Object?>(DocumentReference<T> ref) async {
    final snap = await ref.get();
    reads[ref.path] = (snap.data() as Map<String, dynamic>?) == null ? null : Map.of(snap.data() as Map<String, dynamic>);
    return snap;
  }

  @override
  Transaction set<T>(DocumentReference<T> ref, T data, [SetOptions? options]) {
    writes.add((ref as DocumentReference<Map<String, dynamic>>, data as Map<String, dynamic>, options?.merge == true));
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('${i.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async => Firebase.initializeApp());
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReferenceCollectionCache.reset();
  });
  tearDown(UserDirectory.reset);

  // ----------------------------------------------------------------- A
  group('A. Manual entry switch', () {
    test('missing = true (nobody changes by surprise); false only when stored false', () {
      expect(manualEntryAllowed(null), isTrue);
      expect(manualEntryAllowed({'role': 'supervisor'}), isTrue);
      expect(manualEntryAllowed({'manualEntryAllowed': true}), isTrue);
      expect(manualEntryAllowed({'manualEntryAllowed': false}), isFalse);
    });

    Future<FakeFirebaseFirestore> usersDb() async {
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('adm').set({'name': 'Admin A', 'role': 'admin'});
      await db.collection('users').doc('own').set({'name': 'Owner O', 'role': 'owner'});
      await db.collection('users').doc('mgr').set({'name': 'Mgr', 'role': 'management', 'canEditReports': true});
      await db.collection('users').doc('sup1').set({'name': 'Sup One', 'role': 'supervisor', 'email': 's@x'});
      await db.collection('users').doc('drv').set({'name': 'Driver', 'role': 'driver'});
      return db;
    }

    Future<AdminActor> actor(FakeFirebaseFirestore db, String uid) async {
      final d = (await db.collection('users').doc(uid).get()).data();
      return AdminActor(uid: uid, name: (d?['name'] ?? '').toString(), data: d);
    }

    test('admin / owner switch it: field + MANUAL_ENTRY_CHANGED event (actorUid = me) in one batch', () async {
      final db = await usersDb();
      await setManualEntryAllowed(db: db, actor: await actor(db, 'adm'), targetUid: 'sup1', allowed: false);
      expect((await db.collection('users').doc('sup1').get()).data()!['manualEntryAllowed'], isFalse);
      await setManualEntryAllowed(db: db, actor: await actor(db, 'own'), targetUid: 'sup1', allowed: true);
      final ev = (await db.collection('users').doc('sup1').collection('events').get()).docs.map((d) => d.data()).toList()
        ..sort((a, b) => (a['newValue'] as bool) ? 1 : -1);
      expect(ev, hasLength(2));
      expect([ev[0]['action'], ev[0]['field'], ev[0]['oldValue'], ev[0]['newValue'], ev[0]['actorUid'], ev[0]['actorName']],
          ['MANUAL_ENTRY_CHANGED', 'manualEntryAllowed', true, false, 'adm', 'Admin A']);
      expect([ev[1]['oldValue'], ev[1]['newValue'], ev[1]['actorUid']], [false, true, 'own']);
      expect(ev[0]['at'], isNotNull);
    });

    test('only admin / owner; only supervisors', () async {
      final db = await usersDb();
      for (final who in ['mgr', 'sup1', 'drv']) {
        await expectLater(
          setManualEntryAllowed(db: db, actor: await actor(db, who), targetUid: 'sup1', allowed: false),
          throwsA(isA<AdminActionDenied>()),
          reason: who,
        );
      }
      await expectLater(
        setManualEntryAllowed(db: db, actor: await actor(db, 'adm'), targetUid: 'drv', allowed: false),
        throwsA(isA<AdminActionDenied>()),
      );
      expect((await db.collection('users').doc('sup1').get()).data()!.containsKey('manualEntryAllowed'), isFalse);
      expect((await db.collection('users').doc('sup1').collection('events').get()).docs, isEmpty);
    });

    testWidgets('Manage Users: admin sees the switch on supervisor rows and turns it off', (t) async {
      t.view.physicalSize = const Size(1400, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final db = await usersDb();
      await t.pumpWidget(MaterialApp(home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'adm')));
      await settle(t);
      expect(find.byKey(const ValueKey('manage-users-manual-entry-sup1')), findsOneWidget);
      expect(find.byKey(const ValueKey('manage-users-manual-entry-drv')), findsNothing);
      expect(find.byKey(const ValueKey('manage-users-manual-entry-mgr')), findsNothing);
      await tapKey(t, 'manage-users-manual-entry-sup1');
      await t.pumpAndSettle();
      expect(find.text('Turn manual entry off?'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('manual-entry-confirm-ok')));
      await settle(t);
      expect((await db.collection('users').doc('sup1').get()).data()!['manualEntryAllowed'], isFalse);
      expect((await db.collection('users').doc('sup1').collection('events').get()).docs.single.data()['actorUid'], 'adm');
      expect(find.byTooltip('QR only (tap to allow manual entry)'), findsOneWidget);
    });

    testWidgets('Manage Users: a non-admin viewer gets no switch', (t) async {
      t.view.physicalSize = const Size(1400, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final db = await usersDb();
      await t.pumpWidget(MaterialApp(home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'mgr')));
      await settle(t);
      expect(find.byKey(const ValueKey('manage-users-manual-entry-sup1')), findsNothing);
    });

    Widget dialog(FakeFirebaseFirestore db, List<List<Object?>> out, {required bool allowed}) => MaterialApp(
      home: Scaffold(
        body: NewWorkDialog(
          loadingCategories: kLoadingCategories,
          otherCategories: kOtherCategories,
          currentSiteId: 'site1',
          firestoreOverride: db,
          manualLoadAllowed: allowed,
          onSubmit: (c, a, b, d, e, f, g, h, i, lt, isLoading) => out.add([c, isLoading]),
        ),
      ),
    );

    testWidgets('OFF: Start New Work blocks manual loads with the message; Other work still works', (t) async {
      final db = FakeFirebaseFirestore();
      await db.collection('sites').doc('site1').set({'name': 'SITE A', 'availableCategories': ['Soil', 'Mud']});
      final out = <List<Object?>>[];
      await t.pumpWidget(dialog(db, out, allowed: false));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('new-work-manual-off')), findsOneWidget);
      expect(find.text('Manual entry is turned off. Use the QR scan.'), findsOneWidget);
      expect(find.text('Work Category'), findsOneWidget);
      expect(find.text('Loading Type'), findsNothing);
      expect(t.widget<ChoiceChip>(find.byKey(const ValueKey('new-work-kind-loading'))).onSelected, isNull);
      await t.tap(find.byKey(const ValueKey('new-work-kind-loading')));
      await t.pumpAndSettle();
      expect(find.text('Loading Type'), findsNothing); // still Other work
      expect(find.text('Soil 🚛'), findsNothing);
      await t.tap(find.byKey(const ValueKey('new-work-category')));
      await t.pumpAndSettle();
      await t.tap(find.text('Fuel Filling').last);
      await t.pumpAndSettle();
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(out, [
        ['Fuel Filling', false],
      ]);
    });

    testWidgets('ON (default): Loading is selected and offers the site Loading Types', (t) async {
      final db = FakeFirebaseFirestore();
      await db.collection('sites').doc('site1').set({'name': 'SITE A', 'availableCategories': ['Soil', 'Mud']});
      await t.pumpWidget(dialog(db, [], allowed: true));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('new-work-manual-off')), findsNothing);
      expect(find.text('Loading Type'), findsOneWidget);
      expect(t.widget<ChoiceChip>(find.byKey(const ValueKey('new-work-kind-loading'))).onSelected, isNotNull);
    });

    testWidgets('QR loads are unaffected: a QR-started load still gets its bill with manual entry off', (t) async {
      final db = await seed();
      await db.collection('users').doc('sup1').update({'manualEntryAllowed': false});
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await bill(db))['billNumber'], '4711');
      expect(printer.sent, hasLength(1));
    });
  });

  // ----------------------------------------------------------------- B
  group('B. Automatic bill number (per supervisor) + bill number registry', () {
    Future<int?> counter(FakeFirebaseFirestore db) async =>
        ((await db.collection('counters').doc('loadingBill_global').get()).data()?['value'] as num?)?.toInt();

    test('flag per supervisor, missing = false; number format 0001 ... 9999, 10000; registry ids', () {
      expect(autoBillNumberOn(null), isFalse);
      expect(autoBillNumberOn({'role': 'supervisor'}), isFalse);
      expect(autoBillNumberOn({'autoBillNumber': false}), isFalse);
      expect(autoBillNumberOn({'autoBillNumber': true}), isTrue);
      expect([formatAutoBillNumber(1), formatAutoBillNumber(42), formatAutoBillNumber(9999), formatAutoBillNumber(10000)],
          ['0001', '0042', '9999', '10000']);
      expect(normalizeBillNumber('  b77 '), 'B77');
      expect([billNumberDocId(' b77 '), billNumberDocId('12/3'), billNumberDocId('5%'), billNumberDocId('..'), billNumberDocId('__X__')],
          ['B77', '12%2F3', '5%25', '%2E.', '%5F_X__']);
    });

    Future<FakeFirebaseFirestore> usersDb() async {
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc('adm').set({'name': 'Admin A', 'role': 'admin'});
      await db.collection('users').doc('mgr').set({'name': 'Mgr', 'role': 'management'});
      await db.collection('users').doc('sup1').set({'name': 'Sup One', 'role': 'supervisor'});
      await db.collection('users').doc('sup2').set({'name': 'Sup Two', 'role': 'supervisor'});
      await db.collection('users').doc('drv').set({'name': 'Driver', 'role': 'driver'});
      return db;
    }

    Future<AdminActor> actor(FakeFirebaseFirestore db, String uid) async {
      final d = (await db.collection('users').doc(uid).get()).data();
      return AdminActor(uid: uid, name: (d?['name'] ?? '').toString(), data: d);
    }

    test('admin switches one supervisor: field + AUTO_BILL_NUMBER_CHANGED event; others unchanged', () async {
      final db = await usersDb();
      await setAutoBillNumberForUser(db: db, actor: await actor(db, 'adm'), targetUid: 'sup1', on: true);
      expect((await db.collection('users').doc('sup1').get()).data()!['autoBillNumber'], isTrue);
      expect((await db.collection('users').doc('sup2').get()).data()!.containsKey('autoBillNumber'), isFalse);
      final ev = (await db.collection('users').doc('sup1').collection('events').get()).docs.single.data();
      expect([ev['action'], ev['field'], ev['oldValue'], ev['newValue'], ev['actorUid'], ev['actorName']],
          ['AUTO_BILL_NUMBER_CHANGED', 'autoBillNumber', false, true, 'adm', 'Admin A']);
      expect(ev['at'], isNotNull);
    });

    test('refuses non-admin actors and non-supervisor targets', () async {
      final db = await usersDb();
      for (final who in ['mgr', 'sup2', 'drv']) {
        await expectLater(setAutoBillNumberForUser(db: db, actor: await actor(db, who), targetUid: 'sup1', on: true),
            throwsA(isA<AdminActionDenied>()), reason: who);
      }
      await expectLater(setAutoBillNumberForUser(db: db, actor: await actor(db, 'adm'), targetUid: 'mgr', on: true),
          throwsA(isA<AdminActionDenied>()));
      expect((await db.collection('users').doc('sup1').collection('events').get()).docs, isEmpty);
    });

    testWidgets('Manage Users: admin turns it on next to the QR-only icon; non-admin sees nothing', (t) async {
      t.view.physicalSize = const Size(1400, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final db = await usersDb();
      await t.pumpWidget(MaterialApp(home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'adm')));
      await settle(t);
      expect(find.byKey(const ValueKey('manage-users-auto-bill-sup1')), findsOneWidget);
      expect(find.byKey(const ValueKey('manage-users-manual-entry-sup1')), findsOneWidget);
      expect(find.byKey(const ValueKey('manage-users-auto-bill-drv')), findsNothing);
      await tapKey(t, 'manage-users-auto-bill-sup1');
      await t.pumpAndSettle();
      expect(find.text('Turn automatic bill number on?'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('auto-bill-confirm-ok')));
      await settle(t);
      expect((await db.collection('users').doc('sup1').get()).data()!['autoBillNumber'], isTrue);
      expect(find.byTooltip('Automatic bill number: ON (tap to turn off)'), findsOneWidget);

      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(MaterialApp(home: ManageUsersScreen(firestoreOverride: db, currentUidOverride: 'mgr')));
      await settle(t);
      expect(find.byKey(const ValueKey('manage-users-auto-bill-sup1')), findsNothing);
    });

    test('OFF (default): typed numbers as before, plus their registry doc', () async {
      final db = await seed();
      final b = await issueBill(LoadingBillService(db), 'r1', number: 'b77');
      expect([b.billNumber, (await bill(db))['billNumberSource']], ['b77', 'record']);
      final reg = (await db.collection('bill_numbers').doc('B77').get()).data()!;
      expect(reg.keys.toSet(), {'billId', 'supervisorUid', 'source', 'createdAt'});
      expect([reg['billId'], reg['supervisorUid'], reg['source']], ['s1_r1', 'sup1', 'record']);
      expect(await counter(db), isNull);
    });

    test('ON: 0001, 0002, 0003 in order from the global counter; issuing the same load again takes no number', () async {
      final db = await seed();
      final s = LoadingBillService(db);
      final nums = [for (final r in ['r1', 'r2', 'r3']) (await issueBill(s, r, auto: true)).billNumber];
      expect(nums, ['0001', '0002', '0003']);
      expect(await counter(db), 3);
      expect((await bill(db, 's1_r2'))['billNumberSource'], 'auto');
      expect((await db.collection('bill_numbers').doc('0002').get()).data()!['source'], 'auto');
      expect((await issueBill(s, 'r2', auto: true)).billNumber, '0002');
      expect(await counter(db), 3);
      // No year in it and no per-year counter any more.
      await db.collection('daily_sessions').doc('s1').collection('work_records').doc('r4').set(load());
      expect((await issueBill(s, 'r4', auto: true, now: DateTime(2027, 1, 2))).billNumber, '0004');
      expect((await db.collection('counters').get()).docs.map((d) => d.id), ['loadingBill_global']);
    });

    test('9999 -> 10000', () async {
      final db = await seed();
      await db.collection('counters').doc('loadingBill_global').set({'value': 9998});
      final s = LoadingBillService(db);
      expect((await issueBill(s, 'r1', auto: true)).billNumber, '9999');
      expect((await issueBill(s, 'r2', auto: true)).billNumber, '10000');
    });

    test('a typed number blocks the auto number: auto skips it', () async {
      final db = await seed();
      final s = LoadingBillService(db);
      expect((await issueBill(s, 'r1', auto: true)).billNumber, '0001');
      expect((await issueBill(s, 'r2', number: '0002')).billNumber, '0002'); // an OFF supervisor typed it
      expect((await issueBill(s, 'r3', auto: true)).billNumber, '0003');
      expect(await counter(db), 3);
    });

    test('more than 50 taken in a row: clear error, nothing saved', () async {
      final db = await seed();
      for (var n = 1; n <= kMaxAutoNumberTries; n++) {
        await db.collection('bill_numbers').doc(formatAutoBillNumber(n)).set({'source': 'entered'});
      }
      await expectLater(issueBill(LoadingBillService(db), 'r1', auto: true), throwsA(isA<NoFreeBillNumberException>()));
      expect((await db.collection('loading_bills').doc('s1_r1').get()).exists, isFalse);
      expect(await counter(db), isNull);
    });

    test('a typed duplicate is blocked (any site, any supervisor, any case)', () async {
      final db = await seed();
      await db.collection('daily_sessions').doc('s2').collection('work_records').doc('x').set(load());
      final s = LoadingBillService(db);
      await issueBill(s, 'r1', number: 'B77');
      await expectLater(issueBill(s, 'x', number: ' b77 ', sessionId: 's2', supUid: 'sup2'),
          throwsA(isA<BillNumberTakenException>().having((e) => e.message, 'message',
              'Bill number b77 is already used by another bill')));
      expect((await db.collection('loading_bills').doc('s2_x').get()).exists, isFalse);
      // An auto number already used blocks a typed one too.
      await issueBill(s, 'r2', auto: true);
      await expectLater(issueBill(s, 'r3', number: '0001'), throwsA(isA<BillNumberTakenException>()));
    });

    test('two supervisors at the same time: the slower one retries and gets the next number', () async {
      final db = await seed();
      await db.collection('daily_sessions').doc('s2').collection('work_records').doc('x').set(load());
      var attempts = 0;
      Future<T> runner<T>(TransactionHandler<T> h) async {
        while (true) {
          attempts++;
          final tx = _BufferedTx(db);
          final result = await h(tx);
          if (attempts == 1) {
            // Supervisor 2 on another site commits first (takes 0001).
            await issueBill(LoadingBillService(db), 'x', auto: true, sessionId: 's2', supUid: 'sup2');
          }
          var conflict = false;
          for (final e in tx.reads.entries) {
            final now = (await db.doc(e.key).get()).data();
            if (now.toString() != e.value.toString()) conflict = true;
          }
          if (conflict) continue; // Firestore discards the writes and runs it again
          for (final (ref, data, merge) in tx.writes) {
            await ref.set(data, SetOptions(merge: merge));
          }
          return result;
        }
      }

      final mine = await issueBill(LoadingBillService(db, txRunner: runner), 'r1', auto: true);
      expect(attempts, 2);
      expect(mine.billNumber, '0002');
      expect((await bill(db, 's2_x'))['billNumber'], '0001');
      expect(await counter(db), 2);
      expect((await db.collection('bill_numbers').get()).docs.map((d) => d.id).toSet(), {'0001', '0002'});
    });

    testWidgets('screen ON: no typed field, note shown, number on save; reprint keeps it; registry untouched', (t) async {
      final db = await seed(bill: '');
      await db.collection('users').doc('sup1').update({'autoBillNumber': true});
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer, rec: load(bill: '')));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-auto-number')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-number-field')), findsNothing);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await bill(db))['billNumber'], '0001');
      expect(ascii(printer.sent.single.$2), contains('Bill No: 0001'));
      final regBefore = (await db.collection('bill_numbers').get()).docs.map((d) => d.data()).toList();

      await db.collection('users').doc('sup1').update({'autoBillNumber': false});
      await tapKey(t, 'bill-print'); // reprint
      await settle(t);
      expect(ascii(printer.sent.last.$2), contains('Bill No: 0001'));
      expect((await bill(db))['billNumber'], '0001');
      expect(await counter(db), 1);
      expect((await db.collection('bill_numbers').get()).docs.map((d) => d.data()).toList(), regBefore);
    });

    testWidgets('screen reads the flag fresh at Print: switched on after opening -> automatic', (t) async {
      final db = await seed(bill: '');
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer, rec: load(bill: '')));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-auto-number')), findsNothing);
      await t.enterText(find.byKey(const ValueKey('bill-number-field')), '555');
      await t.pump();
      await db.collection('users').doc('sup1').update({'autoBillNumber': true});
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await bill(db))['billNumber'], '0001');
    });

    testWidgets('another supervisor ON does not affect this one (OFF): typed number', (t) async {
      final db = await seed();
      await db.collection('users').doc('sup2').set({'role': 'supervisor', 'autoBillNumber': true});
      await t.pumpWidget(billScreen(db));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await bill(db))['billNumber'], '4711');
    });

    testWidgets('old bills are unaffected: no registry doc, reprint keeps the number and writes no registry', (t) async {
      final db = await seed();
      await db.collection('loading_bills').doc('s1_r1').set({
        'billNumber': '2026-000005', 'billNumberSource': 'auto', 'billYear': 2026,
        'recordRef': {'sessionId': 's1', 'recordId': 'r1'}, 'companyName': 'NODA CIVIMECH ENGINEERING (PVT) LTD',
        'issuedAt': Timestamp.fromDate(DateTime(2026, 12, 20)), 'lorryNumber': 'LM-6435', 'materialType': 'EX-SOIL',
        'loadingSiteName': 'SITE A', 'unloadingSiteName': 'KELANI YARD', 'supervisorUid': 'sup1',
        'supervisorName': 'SUP ONE', 'printCount': 1,
      });
      await db.collection('counters').doc('loadingBill_2026').set({'value': 5, 'year': 2026});
      await db.collection('users').doc('sup1').update({'autoBillNumber': true});
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(ascii(printer.sent.single.$2), contains('Bill No: 2026-000005'));
      expect((await bill(db))['billNumber'], '2026-000005');
      expect((await db.collection('bill_numbers').get()).docs, isEmpty);
      expect((await db.collection('counters').doc('loadingBill_2026').get()).data(), {'value': 5, 'year': 2026});
      expect(await counter(db), isNull);
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('bill screen ON and blocked-number message: no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        final db = await seed(bill: '');
        await db.collection('users').doc('sup1').update({'autoBillNumber': true});
        await t.pumpWidget(billScreen(db, rec: load(bill: '')));
        await settle(t);
        expect(t.takeException(), isNull);
        // OFF + a typed number already in the registry.
        final db2 = await seed();
        await issueBill(LoadingBillService(db2), 'r2', number: '4711');
        await t.pumpWidget(const SizedBox());
        await t.pumpWidget(billScreen(db2));
        await settle(t);
        await tapKey(t, 'bill-print');
        await settle(t);
        expect(find.textContaining('already used by another bill'), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }
  });

  group('B2. Automatic bill number at load start', () {
    DocumentReference<Map<String, dynamic>> rec(FakeFirebaseFirestore db, String id, [String session = 's1']) =>
        db.collection('daily_sessions').doc(session).collection('work_records').doc(id);
    Map<String, dynamic> Function(String) data(String truck) => (n) => {...load(truck: truck), 'billNumber': n};

    Future<String> start(LoadingBillService s, FakeFirebaseFirestore db, String id,
            {String session = 's1', String sup = 'sup1'}) =>
        s.startLoadWithAutoBillNumber(
          recordRef: rec(db, id, session), sessionId: session, supervisorUid: sup, recordData: data('LM-$id'));

    Future<int?> counter(FakeFirebaseFirestore db) async =>
        ((await db.collection('counters').doc('loadingBill_global').get()).data()?['value'] as num?)?.toInt();

    test('load start: 0001 then 0002 on work_records.billNumber; counter + registry in the same transaction', () async {
      final db = FakeFirebaseFirestore();
      final s = LoadingBillService(db);
      expect(await start(s, db, 'a'), '0001');
      expect(await start(s, db, 'b'), '0002');
      expect((await rec(db, 'a').get()).data()!['billNumber'], '0001');
      expect((await rec(db, 'b').get()).data()!['billNumber'], '0002');
      expect(await counter(db), 2);
      final reg = (await db.collection('bill_numbers').doc('0002').get()).data()!;
      expect(reg.keys.toSet(), {'billId', 'supervisorUid', 'source', 'createdAt', 'sessionId', 'recordId'});
      expect([reg['billId'], reg['supervisorUid'], reg['source'], reg['sessionId'], reg['recordId']],
          ['s1_b', 'sup1', 'auto', 's1', 'b']);
      expect((await db.collection('loading_bills').get()).docs, isEmpty); // no bill until Print
    });

    test('a typed bill holding the next number is skipped; a reserved number blocks a typed one', () async {
      final db = await seed();
      final s = LoadingBillService(db);
      expect(await start(s, db, 'a'), '0001');
      await issueBill(s, 'r2', number: '0002'); // OFF supervisor typed 0002
      expect(await start(s, db, 'b'), '0003');
      await expectLater(issueBill(s, 'r3', number: '0001'), throwsA(isA<BillNumberTakenException>()));
    });

    test('two supervisors at the same time: different numbers (retry)', () async {
      final db = FakeFirebaseFirestore();
      var attempts = 0;
      Future<T> runner<T>(TransactionHandler<T> h) async {
        while (true) {
          attempts++;
          final tx = _BufferedTx(db);
          final result = await h(tx);
          if (attempts == 1) await start(LoadingBillService(db), db, 'other', session: 's2', sup: 'sup2');
          var conflict = false;
          for (final e in tx.reads.entries) {
            if ((await db.doc(e.key).get()).data().toString() != e.value.toString()) conflict = true;
          }
          if (conflict) continue;
          for (final (ref, d, merge) in tx.writes) {
            await ref.set(d, SetOptions(merge: merge));
          }
          return result;
        }
      }

      final mine = await start(LoadingBillService(db, txRunner: runner), db, 'mine');
      expect([attempts, mine], [2, '0002']);
      expect((await rec(db, 'other', 's2').get()).data()!['billNumber'], '0001');
      expect((await rec(db, 'mine').get()).data()!['billNumber'], '0002');
      expect(await counter(db), 2);
    });

    test('failure (offline) creates nothing: no load, no counter, no registry; clear message', () async {
      final db = FakeFirebaseFirestore();
      Future<T> offline<T>(TransactionHandler<T> h) async {
        final tx = _BufferedTx(db);
        await h(tx); // writes stay buffered ...
        throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable'); // ... and never commit
      }

      Object? error;
      try {
        await start(LoadingBillService(db, txRunner: offline), db, 'a');
      } catch (e) {
        error = e;
      }
      expect(error, isA<FirebaseException>());
      expect((await rec(db, 'a').get()).exists, isFalse);
      expect(await counter(db), isNull);
      expect((await db.collection('bill_numbers').get()).docs, isEmpty);
      expect(autoBillStartErrorText(error!), contains('needs the internet'));
      expect(autoBillStartErrorText(const NoFreeBillNumberException()), contains('No free automatic bill number'));
    });

    testWidgets('Print Bill reuses the number given at load start (no new number, registry untouched)', (t) async {
      final db = await seed();
      await db.collection('users').doc('sup1').update({'autoBillNumber': true});
      final s = LoadingBillService(db);
      await start(s, db, 'r9');
      final loadData = (await rec(db, 'r9').get()).data()!;
      final regBefore = (await db.collection('bill_numbers').doc('0001').get()).data();
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, recordId: 'r9', printer: printer, rec: loadData));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-auto-number')), findsNothing); // the load has its number
      expect(find.byKey(const ValueKey('bill-number-field')), findsNothing);
      await tapKey(t, 'bill-print');
      await settle(t);
      final b = await bill(db, 's1_r9');
      expect([b['billNumber'], b['billNumberSource']], ['0001', 'auto']);
      expect(ascii(printer.sent.single.$2), contains('Bill No: 0001'));
      expect(await counter(db), 1);
      expect((await db.collection('bill_numbers').doc('0001').get()).data(), regBefore);

      // Reprint: same number.
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(ascii(printer.sent.last.$2), contains('Bill No: 0001'));
    });

    testWidgets('a load started before the switch keeps its typed number when printed with auto ON', (t) async {
      final db = await seed(); // load r1 has the typed number 4711
      await db.collection('users').doc('sup1').update({'autoBillNumber': true});
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await bill(db))['billNumber'], '4711');
      expect(await counter(db), isNull);
    });

    Future<FakeFirebaseFirestore> sitesDb() async {
      final db = FakeFirebaseFirestore();
      await db.collection('sites').doc('site1').set({'name': 'SITE A', 'availableCategories': ['Soil']});
      await db.collection('sites').doc('u1').set({'name': 'KELANI YARD', 'location': 'COLOMBO'});
      return db;
    }

    Widget dialog(FakeFirebaseFirestore db, List<List<Object?>> out, {required bool auto}) => MaterialApp(
      home: Scaffold(
        body: NewWorkDialog(
          loadingCategories: kLoadingCategories,
          otherCategories: kOtherCategories,
          currentSiteId: 'site1',
          firestoreOverride: db,
          autoBillNumber: auto,
          onSubmit: (c, truck, billNo, unl, km, sm, drv, cube, op, lt, isLoading) => out.add([c, billNo, isLoading]),
        ),
      ),
    );

    Future<void> fillLoad(WidgetTester t) async {
      await t.tap(find.byKey(const ValueKey('new-work-loading-type')));
      await t.pumpAndSettle();
      await t.tap(find.text('Soil 🚛').last);
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, 'Enter or choose truck number'), 'LK-6085');
      await t.tap(find.text('Private Load'));
      await t.pumpAndSettle();
      await t.tap(find.text('Search or type unloading site name'));
      await t.pumpAndSettle();
      await t.tap(find.text('KELANI YARD'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, 'Distance (KM) *'), '12');
    }

    testWidgets('Start New Work ON: no Bill Number field, note shown, not required', (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final out = <List<Object?>>[];
      await t.pumpWidget(dialog(await sitesDb(), out, auto: true));
      await t.pumpAndSettle();
      await fillLoad(t);
      expect(find.byKey(const ValueKey('new-work-bill-number')), findsNothing);
      expect(find.byKey(const ValueKey('new-work-auto-bill')), findsOneWidget);
      expect(find.textContaining('Bill number is automatic'), findsOneWidget);
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(out, [
        ['Soil', '', true],
      ]);
    });

    testWidgets('Start New Work OFF: unchanged (field shown and required)', (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final out = <List<Object?>>[];
      await t.pumpWidget(dialog(await sitesDb(), out, auto: false));
      await t.pumpAndSettle();
      await fillLoad(t);
      expect(find.byKey(const ValueKey('new-work-auto-bill')), findsNothing);
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(find.text('Bill Number is required for loading work.'), findsOneWidget);
      expect(out, isEmpty);
      await t.enterText(find.byKey(const ValueKey('new-work-bill-number')), '4711');
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(out, [
        ['Soil', '4711', true],
      ]);
    });

    testWidgets('QR bill-number step: ON = no dialog (automatic); OFF = typed number as before', (t) async {
      final results = <String?>[];
      await t.pumpWidget(MaterialApp(
        home: Builder(
          builder: (c) => Column(
            children: [
              ElevatedButton(
                key: const ValueKey('qr-on'),
                onPressed: () async => results.add(await showQrBillNumberDialog(c, autoBillNumber: true)),
                child: const Text('on'),
              ),
              ElevatedButton(
                key: const ValueKey('qr-off'),
                onPressed: () async => results.add(await showQrBillNumberDialog(c, autoBillNumber: false)),
                child: const Text('off'),
              ),
            ],
          ),
        ),
      ));
      await t.tap(find.byKey(const ValueKey('qr-on')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('qr-bill-number-dialog')), findsNothing);
      expect(results, ['']);
      await t.tap(find.byKey(const ValueKey('qr-off')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('qr-bill-number')), findsOneWidget);
      await t.tap(find.text('SUBMIT'));
      await t.pumpAndSettle();
      expect(find.text('Bill Number is required'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('qr-bill-number')), '815');
      await t.tap(find.text('SUBMIT'));
      await t.pumpAndSettle();
      expect(results, ['', '815']);
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('Start New Work with the automatic note: no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(dialog(await sitesDb(), [], auto: true));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('new-work-loading-type')));
        await t.pumpAndSettle();
        await t.tap(find.text('Soil 🚛').last);
        await t.pumpAndSettle();
        await t.dragUntilVisible(find.byKey(const ValueKey('new-work-auto-bill')), find.byType(SingleChildScrollView).first,
            const Offset(0, -100));
        expect(t.takeException(), isNull);
        await t.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: SizedBox(width: size.width - 80, child: const AutoBillNumberNote())))));
        expect(t.takeException(), isNull);
      });
    }
  });

  // ----------------------------------------------------------------- C
  group('C. Printed copies', () {
    testWidgets('first print and reprint each write one copy, in the same batch as printCount', (t) async {
      final db = await seed();
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      var p = await prints(db);
      expect(p, hasLength(1));
      final c = p.single;
      expect(c.keys.toSet(), {
        'billId', 'billNumber', 'companyName', 'companyPhone', 'issuedAt', 'lorryNumber', 'loadingSiteName',
        'unloadingSiteName', 'supervisorUid', 'supervisorName', 'materialType', 'printNumber', 'printedAt',
        'printedByUid', 'printedByName', 'via', 'charsPerLine', 'settingsVersion', 'lines',
      });
      expect(c['settingsVersion'], 0); // no central style saved: defaults
      expect([c['billId'], c['billNumber'], c['companyName'], c['companyPhone'], c['lorryNumber'], c['loadingSiteName'],
          c['unloadingSiteName'], c['supervisorUid'], c['supervisorName'], c['materialType'], c['printNumber'],
          c['printedByUid'], c['printedByName'], c['via'], c['charsPerLine']],
          ['s1_r1', '4711', 'NODA CIVIMECH ENGINEERING (PVT) LTD', '0112405727', 'LM-6435', 'SITE A', 'KELANI YARD',
          'sup1', 'SUP ONE', 'EX-SOIL', 1, 'sup1', 'Viewer', 'bluetooth', 26]);
      expect(c['printedAt'], isA<Timestamp>());
      expect(c['issuedAt'], isA<Timestamp>());
      // The exact printed lines.
      final b = LoadingBill.fromMap('s1_r1', await bill(db));
      final expected = billPrintLines(b.copyWith(printCount: 0).toPrintData(), kSettings).map((l) => l.toString()).toList();
      expect(billLinesFromMaps(c['lines']).map((l) => l.toString()).toList(), expected);
      expect(ascii(printer.sent.single.$2), contains('Bill No: 4711'));

      await tapKey(t, 'bill-print');
      await settle(t);
      p = await prints(db);
      expect(p.map((x) => x['printNumber']), [1, 2]);
      expect((await bill(db))['printCount'], 2);
      // Each copy shows its own printNumber as "PRINT n"; no REPRINT.
      for (final x in p) {
        final ls = billLinesFromMaps(x['lines']).map((l) => l.text).toList();
        expect(ls.where((l) => l.startsWith('PRINT ')), ['PRINT ${x['printNumber']}']);
        expect(ls.any((l) => l.contains('REPRINT')), isFalse);
      }
    });

    testWidgets('copies never change: a company change later leaves copy #1 as printed', (t) async {
      final db = await seed();
      await t.pumpWidget(billScreen(db));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      final first = (await prints(db)).single;
      await tapKey(t, 'bill-company-edit');
      await t.pumpAndSettle();
      await t.tap(find.text('CEYLON MINERAL CORPORATION (PVT) LTD').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('bill-company-change-ok')));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      final p = await prints(db);
      expect(p[0], first);
      expect(p[1]['companyName'], 'CEYLON MINERAL CORPORATION (PVT) LTD');
    });

    testWidgets('web print also keeps a copy (via browser, no frame)', (t) async {
      webPrintOverride = (bytes) async => true;
      addTearDown(() => webPrintOverride = null);
      final db = await seed();
      await t.pumpWidget(billScreen(db, web: true));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      final c = (await prints(db)).single;
      expect([c['via'], c['printNumber']], ['browser', 1]);
    });

    test('filters: date range, supervisor, site, lorry, bill number; newest first', () {
      LoadingBill b(String id, DateTime at, {String sup = 'A', String site = 'S1', String lorry = 'LM-1', String n = '1'}) =>
          LoadingBill.fromMap(id, {
            'billNumber': n, 'issuedAt': Timestamp.fromDate(at), 'supervisorName': sup,
            'loadingSiteName': site, 'lorryNumber': lorry,
          });
      final all = [
        b('old', DateTime(2026, 11, 1)),
        b('x1', DateTime(2026, 12, 20, 8), sup: 'A', n: '2026-000010'),
        b('x2', DateTime(2026, 12, 22, 9), sup: 'B', site: 'S2', lorry: 'WP KA-9'),
        b('x3', DateTime(2026, 12, 24, 23, 59), sup: 'A', lorry: 'wp ka-77'),
      ];
      LoadingBillsFilter f({String? sup, String? site, String lorry = '', String n = ''}) => LoadingBillsFilter(
        from: DateTime(2026, 12, 1), to: DateTime(2026, 12, 24), supervisorName: sup, siteName: site, lorry: lorry, billNumber: n,
      );
      ids(LoadingBillsFilter x) => filterLoadingBills(all, x).map((e) => e.id).toList();
      expect(ids(f()), ['x3', 'x2', 'x1']);
      expect(ids(f(sup: 'A')), ['x3', 'x1']);
      expect(ids(f(site: 'S2')), ['x2']);
      expect(ids(f(lorry: 'KA')), ['x3', 'x2']);
      expect(ids(f(n: '000010')), ['x1']);
    });

    Future<FakeFirebaseFirestore> billsDb(String role, String uid) async {
      final db = FakeFirebaseFirestore();
      await db.collection('users').doc(uid).set({'name': 'Me', 'role': role});
      Future<void> add(String id, String supUid, String supName, DateTime at, String lorry) async {
        await db.collection('loading_bills').doc(id).set({
          'billNumber': 'N-$id', 'issuedAt': Timestamp.fromDate(at), 'supervisorUid': supUid, 'supervisorName': supName,
          'loadingSiteName': 'SITE A', 'unloadingSiteName': 'KELANI YARD WITH A VERY LONG UNLOADING NAME', 'lorryNumber': lorry,
          'materialType': 'EX-SOIL', 'companyName': 'NODA CIVIMECH ENGINEERING (PVT) LTD', 'printCount': 1,
          'recordRef': {'sessionId': 's1', 'recordId': id},
        });
        await db.collection('loading_bills').doc(id).collection('prints').add({
          'printNumber': 1, 'printedAt': Timestamp.fromDate(at), 'printedByName': supName, 'printedByUid': supUid,
          'companyName': 'NODA CIVIMECH ENGINEERING (PVT) LTD', 'via': 'bluetooth',
          'lines': billLinesToMaps([BillLine('LOADING DETAILS', align: kAlignCenter, bold: true), BillLine('Bill No: N-$id')]),
        });
      }
      await add('b1', 'sup1', 'SUP ONE', DateTime(2026, 12, 23, 10), 'LM-6435');
      await add('b2', 'sup2', 'SUP TWO', DateTime(2026, 12, 24, 9), 'WP KA-1234');
      return db;
    }

    Widget list(FakeFirebaseFirestore db, String uid, {bool web = false}) => MaterialApp(
      home: LoadingBillsScreen(
        firestoreOverride: db, currentUidOverride: uid, isWebOverride: web,
        printerOverride: FakePrinter(), settingsLoader: () async => kSettings, nowOverride: DateTime(2026, 12, 24, 12),
      ),
    );

    testWidgets('admin: all bills newest first, switch shown, filters, detail with copy + history + reprint', (t) async {
      final db = await billsDb('admin', 'adm');
      await db.collection('loading_bills').doc('b1').update({
        'previousCompanyName': 'CEYLON MINERAL CORPORATION (PVT) LTD', 'companyChangedByName': 'Boss',
        'companyChangedAt': Timestamp.fromDate(DateTime(2026, 12, 23, 11)),
      });
      await db.collection('loading_bills').doc('b1').collection('prints').add({
        'printNumber': 2, 'printedAt': Timestamp.fromDate(DateTime(2026, 12, 23, 12)), 'printedByName': 'Boss',
        'companyName': 'NODA CIVIMECH ENGINEERING (PVT) LTD', 'via': 'bluetooth',
        'lines': billLinesToMaps(const [BillLine('REPRINT #1'), BillLine('Bill No: N-b1')]),
      });
      await t.pumpWidget(list(db, 'adm'));
      await settle(t);
      expect(find.byKey(const ValueKey('auto-bill-number-switch')), findsNothing); // per supervisor now
      final rows = find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('loading-bills-row-'));
      expect(t.widgetList(rows).map((w) => (w.key as ValueKey).value), ['loading-bills-row-b2', 'loading-bills-row-b1']);
      await t.enterText(find.byKey(const ValueKey('loading-bills-lorry')), 'ka-12');
      await t.pump();
      expect(find.byKey(const ValueKey('loading-bills-row-b1')), findsNothing);
      expect(find.byKey(const ValueKey('loading-bills-row-b2')), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('loading-bills-lorry')), '');
      await t.enterText(find.byKey(const ValueKey('loading-bills-number')), 'n-b1');
      await t.pump();
      expect(find.byKey(const ValueKey('loading-bills-row-b2')), findsNothing);

      await tapKey(t, 'loading-bills-row-b1');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-detail-reprint')), findsOneWidget); // Android admin
      expect(find.byKey(const ValueKey('bill-detail-company-change')), findsOneWidget);
      expect(find.textContaining('Print #2'), findsOneWidget); // newest copy shown
      expect(find.text('REPRINT #1'), findsOneWidget);
      await t.dragUntilVisible(
          find.byKey(const ValueKey('bill-detail-print-1')), find.byType(ListView).last, const Offset(0, -200));
      await tapKey(t, 'bill-detail-print-1');
      await settle(t);
      await t.dragUntilVisible(find.byKey(const ValueKey('bill-detail-copy-label')), find.byType(ListView).last,
          const Offset(0, 200));
      expect(find.textContaining('Print #1'), findsOneWidget);
      expect(find.text('REPRINT #1'), findsNothing);
      expect(find.text('Bill No: N-b1'), findsOneWidget);
    });

    testWidgets('admin on web: view only (no reprint)', (t) async {
      final db = await billsDb('owner', 'own');
      await t.pumpWidget(list(db, 'own', web: true));
      await settle(t);
      await tapKey(t, 'loading-bills-row-b1');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-detail-reprint')), findsNothing);
    });

    testWidgets('management: all bills, view only, no switch, no reprint', (t) async {
      final db = await billsDb('management', 'mgr');
      await t.pumpWidget(list(db, 'mgr'));
      await settle(t);
      expect(find.byKey(const ValueKey('loading-bills-view-only')), findsOneWidget);
      expect(find.byKey(const ValueKey('auto-bill-number-switch')), findsNothing);
      expect(find.byKey(const ValueKey('loading-bills-row-b1')), findsOneWidget);
      expect(find.byKey(const ValueKey('loading-bills-row-b2')), findsOneWidget);
      await tapKey(t, 'loading-bills-row-b2');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-detail-reprint')), findsNothing);
      expect(find.text('Bill No: N-b2'), findsOneWidget);
    });

    testWidgets('supervisor: own bills only', (t) async {
      final db = await billsDb('supervisor', 'sup1');
      await t.pumpWidget(list(db, 'sup1'));
      await settle(t);
      expect(find.byKey(const ValueKey('loading-bills-own-only')), findsOneWidget);
      expect(find.byKey(const ValueKey('loading-bills-row-b1')), findsOneWidget);
      expect(find.byKey(const ValueKey('loading-bills-row-b2')), findsNothing);
      expect(find.byKey(const ValueKey('loading-bills-supervisor')), findsNothing);
      expect(find.byKey(const ValueKey('auto-bill-number-switch')), findsNothing);
      await tapKey(t, 'loading-bills-row-b1');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-detail-reprint')), findsNothing);
    });

    testWidgets('other roles: no access', (t) async {
      final db = await billsDb('driver', 'drv');
      await t.pumpWidget(list(db, 'drv'));
      await settle(t);
      expect(find.byKey(const ValueKey('loading-bills-no-access')), findsOneWidget);
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('list and detail: no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        final db = await billsDb('admin', 'adm');
        await t.pumpWidget(list(db, 'adm'));
        await settle(t);
        expect(t.takeException(), isNull);
        await tapKey(t, 'loading-bills-row-b2');
        await settle(t);
        expect(t.takeException(), isNull);
      });
    }
  });
}
