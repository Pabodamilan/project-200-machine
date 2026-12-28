// Loading Bills lists EVERY load (work_records isLoadingCategory), printed
// or not, merged with loading_bills by {sessionId}_{recordId}; Status
// filter with counts; unprinted loads open as drafts (nothing written).
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/loading_bill.dart';
import 'package:project_200_machine/loading_bills_screen.dart';
import 'package:project_200_machine/receipt_printer.dart';
import 'package:shared_preferences/shared_preferences.dart';

const kSettings = PrinterSettings(printerAddress: 'AA:BB', printerName: 'Qsprinter');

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

Future<void> tall(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1200, 2400));
  addTearDown(() => t.binding.setSurfaceSize(null));
}

Map<String, dynamic> loadData(String number, String date, {String sup = 'SUP ONE', bool loading = true, String truck = 'LM-1'}) => {
  'isLoadingCategory': loading,
  'billNumber': number,
  'truckNumber': truck,
  'category': 'EX-SOIL',
  'siteName': 'SITE A',
  'unloadingSiteName': 'KELANI YARD',
  'supervisorName': sup,
  'date': date,
  'loadStartedAt': Timestamp.fromDate(DateTime.parse('$date 08:00:00')),
};

Map<String, dynamic> billData(String s, String r, String number, DateTime at, int printCount, String supUid) => {
  'billNumber': number,
  'issuedAt': Timestamp.fromDate(at),
  'supervisorUid': supUid,
  'supervisorName': supUid == 'sup1' ? 'SUP ONE' : 'SUP TWO',
  'loadingSiteName': 'SITE A',
  'unloadingSiteName': 'KELANI YARD',
  'lorryNumber': 'LM-1',
  'materialType': 'EX-SOIL',
  'companyName': 'CEYLON MINERAL CORPORATION (PVT) LTD',
  'companyPhone': '0110000000',
  'printCount': printCount,
  'recordRef': {'sessionId': s, 'recordId': r},
};

// s1 (sup1, today-1): r1 printed x2, r2 not printed (no bill doc), r3 no
// number, r4 not a loading record. s2 (sup2): r1 bill doc with printCount
// 0, r2 printed AFTER the range (bill found by id). s0 (sup1, 2025): an
// old unprinted load. A driver_sessions record (not a load).
Future<FakeFirebaseFirestore> db(String role, String uid) async {
  final d = FakeFirebaseFirestore();
  await d.collection('users').doc(uid).set({'name': 'Me', 'role': role});
  final sessions = d.collection('daily_sessions');
  await sessions.doc('s1').set({'supervisorUid': 'sup1', 'date': '2026-12-26'});
  await sessions.doc('s2').set({'supervisorUid': 'sup2', 'date': '2026-12-25'});
  await sessions.doc('s0').set({'supervisorUid': 'sup1', 'date': '2025-06-01'});
  Future<void> rec(String s, String r, Map<String, dynamic> data) => sessions.doc(s).collection('work_records').doc(r).set(data);
  await rec('s1', 'r1', loadData('0101', '2026-12-26'));
  await rec('s1', 'r2', loadData('0102', '2026-12-26'));
  await rec('s1', 'r3', loadData('', '2026-12-26', truck: 'NN-3'));
  await rec('s1', 'r4', loadData('0104', '2026-12-26', loading: false));
  await rec('s2', 'r1', loadData('B-7', '2026-12-25', sup: 'SUP TWO'));
  await rec('s2', 'r2', loadData('0103', '2026-12-25', sup: 'SUP TWO'));
  await rec('s0', 'r1', loadData('0042', '2025-06-01'));
  await d.collection('driver_sessions').doc('d1').collection('work_records').doc('w1').set(loadData('0101', '2026-12-26'));
  final bills = d.collection('loading_bills');
  await bills.doc('s1_r1').set(billData('s1', 'r1', '0101', DateTime(2026, 12, 26, 9), 2, 'sup1'));
  await bills.doc('s1_r1').collection('prints').add({
    'printNumber': 2,
    'printedAt': Timestamp.fromDate(DateTime(2026, 12, 26, 10)),
    'printedByName': 'SUP ONE',
    'via': 'bluetooth',
    'charsPerLine': 32,
    'lines': billLinesToMaps(const [BillLine('LOADING DETAILS'), BillLine('Bill No: 0101')]),
  });
  await bills.doc('s2_r1').set(billData('s2', 'r1', 'B-7', DateTime(2026, 12, 25, 9), 0, 'sup2'));
  await bills.doc('s2_r2').set(billData('s2', 'r2', '0103', DateTime(2027, 1, 5, 9), 1, 'sup2'));
  return d;
}

final saved = <(String, Uint8List)>[];

Widget list(FakeFirebaseFirestore d, String uid, {bool web = true}) => MaterialApp(
  home: LoadingBillsScreen(
    firestoreOverride: d,
    currentUidOverride: uid,
    isWebOverride: web,
    settingsLoader: () async => kSettings,
    nowOverride: DateTime(2026, 12, 27, 12),
    pngSaverOverride: (name, bytes) async {
      saved.add((name, bytes));
      return true;
    },
  ),
);

List<String> rowIds(WidgetTester t) => t
    .widgetList(find.byWidgetPredicate(
        (w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('loading-bills-row-')))
    .map((w) => '${(w.key as ValueKey).value}'.substring('loading-bills-row-'.length))
    .toList();

String chip(WidgetTester t, String id) => (t.widget(find.descendant(
        of: find.byKey(ValueKey('loading-bills-status-$id')), matching: find.byType(Text))) as Text)
    .data!;

String filterLabel(WidgetTester t, String key) => (t.widget(find.descendant(
        of: find.byKey(ValueKey('loading-bills-filter-$key')), matching: find.byType(Text))) as Text)
    .data!;

void main() {
  setUp(() {
    saved.clear();
    SharedPreferences.setMockInitialValues({});
  });

  test('rows: load without bill doc = NOT PRINTED draft, bill wins when it exists', () {
    const company = BillCompany('NODA', '011');
    final rows = mergeLoadsAndBills(
      [
        (sessionId: 's', recordId: 'a', data: loadData('7', '2026-12-26'), supervisorUid: 'u'),
        (sessionId: 's', recordId: 'b', data: loadData('', '2026-12-26'), supervisorUid: 'u'),
      ],
      [LoadingBill.fromMap('s_a', billData('s', 'a', '7', DateTime(2026, 12, 26), 3, 'u'))],
      company,
    );
    final a = rows.firstWhere((r) => r.id == 's_a'), b = rows.firstWhere((r) => r.id == 's_b');
    expect([a.printed, a.printCount, a.display.companyName], [true, 3, 'CEYLON MINERAL CORPORATION (PVT) LTD']);
    expect([b.printed, b.hasNumber, b.display.companyName, b.display.lorryNumber, b.display.materialType],
        [false, false, 'NODA', 'LM-1', 'EX-SOIL']);
    expect(b.draftBill.issuedAt, DateTime(2026, 12, 26, 8));
    expect(rowMatchesStatus(a, LoadingBillsStatus.printed), isTrue);
    expect(rowMatchesStatus(b, LoadingBillsStatus.notPrinted), isTrue);
    expect(rowMatchesStatus(b, LoadingBillsStatus.printed), isFalse);
    expect(ymdDays(DateTime(2026, 12, 30), DateTime(2027, 1, 2)), ['2026-12-30', '2026-12-31', '2027-01-01', '2027-01-02']);
  });

  testWidgets('admin: every load listed; printed / not printed / no number; drivers and non-loads excluded', (t) async {
    await tall(t);
    final d = await db('admin', 'adm');
    await t.pumpWidget(list(d, 'adm'));
    await settle(t);
    expect(rowIds(t).toSet(), {'s1_r1', 's1_r2', 's1_r3', 's2_r1', 's2_r2'});
    expect(chip(t, 's1_r1'), 'PRINTED x2');
    expect(chip(t, 's1_r2'), 'NOT PRINTED');
    expect(chip(t, 's1_r3'), 'NOT PRINTED');
    expect(chip(t, 's2_r1'), 'NOT PRINTED'); // bill doc, printCount 0
    expect(chip(t, 's2_r2'), 'PRINTED x1'); // printed after the range
    expect(find.textContaining('No number  ·  NN-3'), findsOneWidget);
    // Company: the bill's when printed, the default (a) otherwise.
    expect(find.textContaining('CEYLON MINERAL CORPORATION (PVT) LTD'), findsNWidgets(3));
    expect(find.textContaining(kDefaultCompanyAName), findsNWidgets(2));

    expect(filterLabel(t, 'all'), 'All 5');
    expect(filterLabel(t, 'printed'), 'Printed 2');
    expect(filterLabel(t, 'not-printed'), 'Not printed 3');
    await tapKey(t, 'loading-bills-filter-printed');
    await settle(t);
    expect(rowIds(t).toSet(), {'s1_r1', 's2_r2'});
    await tapKey(t, 'loading-bills-filter-not-printed');
    await settle(t);
    expect(rowIds(t).toSet(), {'s1_r2', 's1_r3', 's2_r1'});
    // Counts follow the other filters.
    await t.enterText(find.byKey(const ValueKey('loading-bills-lorry')), 'nn');
    await settle(t);
    expect(rowIds(t), ['s1_r3']);
    expect([filterLabel(t, 'all'), filterLabel(t, 'printed'), filterLabel(t, 'not-printed')],
        ['All 1', 'Printed 0', 'Not printed 1']);
    await tapKey(t, 'loading-bills-filter-all');
    await settle(t);
    expect(rowIds(t), ['s1_r3']);
  });

  testWidgets('search by number (all dates) finds an unprinted load without a bill doc', (t) async {
    await tall(t);
    final d = await db('admin', 'adm');
    await t.pumpWidget(list(d, 'adm'));
    await settle(t);
    expect(rowIds(t), isNot(contains('s0_r1')));
    await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '42');
    await settle(t);
    expect(rowIds(t), ['s0_r1']); // 0042, 2025, never printed
    expect(chip(t, 's0_r1'), 'NOT PRINTED');
    await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '0101');
    await settle(t);
    expect(rowIds(t), ['s1_r1']); // the driver_sessions record is not a load
    expect(await d.collection('loading_bills').doc('s0_r1').get().then((s) => s.exists), isFalse);
  });

  testWidgets('supervisor: only loads of own sessions (incl. search)', (t) async {
    await tall(t);
    final d = await db('supervisor', 'sup1');
    await t.pumpWidget(list(d, 'sup1'));
    await settle(t);
    expect(rowIds(t).toSet(), {'s1_r1', 's1_r2', 's1_r3'});
    expect(filterLabel(t, 'all'), 'All 3');
    expect(filterLabel(t, 'printed'), 'Printed 1');
    await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '42');
    await settle(t);
    expect(rowIds(t), ['s0_r1']);
    await t.enterText(find.byKey(const ValueKey('loading-bills-number')), 'b-7');
    await settle(t);
    expect(rowIds(t), isEmpty); // sup2's load
    await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '0103');
    await settle(t);
    expect(rowIds(t), isEmpty);
  });

  testWidgets('unprinted load: detail = draft (no watermark, draft PNG), nothing written', (t) async {
    await tall(t);
    final d = await db('management', 'mgr');
    await t.pumpWidget(list(d, 'mgr'));
    await settle(t);
    await tapKey(t, 'loading-bills-row-s1_r2');
    await settle(t);
    expect(find.text('Bill No 0102'), findsOneWidget);
    expect(find.byKey(const ValueKey('bill-detail-rebuilt')), findsOneWidget);
    expect(find.byKey(const ValueKey('bill-printed-watermark')), findsNothing);
    expect(find.byKey(const ValueKey('bill-detail-reprint')), findsNothing); // management: view only
    expect(find.textContaining('Bill No: 0102'), findsOneWidget); // the rebuilt bill lines
    await tapKey(t, 'bill-detail-png');
    await settle(t);
    expect(saved.single.$1, 'Bill_0102_2026-12-26_draft.png');
    expect(await d.collection('loading_bills').doc('s1_r2').get().then((s) => s.exists), isFalse);
  });

  testWidgets('row download: unprinted load -> draft PNG; printed -> PNG of the copy', (t) async {
    await tall(t);
    final d = await db('admin', 'adm');
    await t.pumpWidget(list(d, 'adm'));
    await settle(t);
    await tapKey(t, 'loading-bills-png-s1_r3');
    await settle(t);
    expect(saved.last.$1, 'Bill_NONUMBER_2026-12-26_draft.png');
    await tapKey(t, 'loading-bills-png-s1_r1');
    await settle(t);
    expect(saved.last.$1, 'Bill_0101_2026-12-26.png');
  });

  testWidgets('printed bill detail keeps the watermark; admin on Android gets Print on an unprinted load', (t) async {
    await tall(t);
    final d = await db('admin', 'adm');
    await t.pumpWidget(list(d, 'adm', web: false));
    await settle(t);
    await tapKey(t, 'loading-bills-row-s1_r1');
    await settle(t);
    expect(find.byKey(const ValueKey('bill-printed-watermark')), findsOneWidget);
    expect(find.text('Reprint'), findsOneWidget);
    await t.pageBack();
    await t.pumpAndSettle();
    await tapKey(t, 'loading-bills-row-s1_r2');
    await settle(t);
    expect(find.byKey(const ValueKey('bill-detail-reprint')), findsOneWidget);
    expect(find.text('Print'), findsOneWidget);
  });

  for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
    testWidgets('no overflow at ${size.width.toInt()} px (status filter, no-number row, draft detail)', (t) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      final d = await db('admin', 'adm');
      await t.pumpWidget(list(d, 'adm'));
      await settle(t);
      expect(t.takeException(), isNull);
      await tapKey(t, 'loading-bills-filter-not-printed');
      await settle(t);
      expect(t.takeException(), isNull);
      await tapKey(t, 'loading-bills-row-s1_r3');
      await settle(t);
      expect(t.takeException(), isNull);
    });
  }
}
