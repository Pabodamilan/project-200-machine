// Site Reports "Change date": admin/owner always, management only with
// canEditReports, nobody else. Updates the report's 'date' (+ audit fields)
// and its unloading_feed mirror; never renames docs, never touches the
// parent daily_sessions doc, never creates a duplicate row.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

DateTime _today() {
  final n = DateTime.now();
  return DateTime(n.year, n.month, n.day);
}

String _key(DateTime d) => reportDateKey(d);

Future<FakeFirebaseFirestore> _seed(
  String role, {
  bool canEditReports = false,
}) async {
  final db = FakeFirebaseFirestore();
  final today = _key(_today());
  await db.collection('users').doc('uidMe').set({
    'name': 'Me',
    'role': role,
    'canEditReports': canEditReports,
  });
  await db.collection('sites').doc('site1').set({'name': 'SITE A'});
  final session = db.collection('daily_sessions').doc('s1');
  await session.set({'supervisorUid': 'sup1', 'date': today});
  final common = {
    'isLoadingCategory': true,
    'date': today,
    'machineName': 'EX-1',
    'siteName': 'SITE A',
    'siteId': 'site1',
    'supervisorName': 'SUP ONE',
    'loadType': 'company',
    'isCompleted': true,
  };
  await session.collection('work_records').doc('r1').set({
    ...common,
    'truckNumber': 'TRK-ONE',
    'billNumber': '11',
    'unloadingSiteName': 'DUMP',
    'unloadingSiteId': 'dump1',
  });
  await session.collection('work_records').doc('r2').set({
    ...common,
    'truckNumber': 'TRK-TWO',
    'billNumber': '12',
  });
  await db.collection('manual_site_reports').doc('m1').set({
    'date': today,
    'isManualEntry': true,
    'truckNumber': 'TRK-MANUAL',
    'billNumber': '13',
    'siteName': 'SITE A',
    'siteId': 'site1',
    'supervisorName': 'SUP TWO',
    'loadType': 'company',
  });
  await db
      .collection('unloading_feed')
      .doc('dump1')
      .collection('loads')
      .doc('r1')
      .set({'date': today, 'billNumber': '11', 'unloadingSiteId': 'dump1'});
  return db;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _pump(
  WidgetTester tester,
  FakeFirebaseFirestore db, {
  Size size = const Size(2400, 1600),
  DateTime? pickReturns,
  bool usePickerOverride = true,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: ManagementSiteReportsScreen(
        firestoreOverride: db,
        currentUidOverride: 'uidMe',
        reportDatePickerOverride: usePickerOverride
            ? (_, _, _) async => pickReturns
            : null,
      ),
    ),
  );
  await _settle(tester);
}

Future<void> _reopen(WidgetTester tester, FakeFirebaseFirestore db) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    MaterialApp(
      home: ManagementSiteReportsScreen(
        firestoreOverride: db,
        currentUidOverride: 'uidMe',
      ),
    ),
  );
  await _settle(tester);
}

// Calls the button's onPressed directly so it works even when the Actions
// column is scrolled off-screen (390 px).
Future<void> _pressChangeDate(WidgetTester tester, String id) async {
  final button = tester.widget<IconButton>(find.byKey(ValueKey('change-date-$id')));
  button.onPressed!();
  await _settle(tester);
}

List<String?> _rowTexts(WidgetTester tester, String truck) {
  final table = tester.widget<DataTable>(find.byType(DataTable));
  final rows = table.rows.where(
    (r) => r.cells.any((c) => c.child is Text && (c.child as Text).data == truck),
  );
  expect(rows.length, lessThanOrEqualTo(1), reason: 'duplicate row for $truck');
  if (rows.isEmpty) return const [];
  return rows.first.cells.map((c) => c.child).whereType<Text>().map((t) => t.data).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();

  final sheetRows = <(String, List<dynamic>, String?)>[];

  setUpAll(() async {
    await Firebase.initializeApp();
  });

  setUp(() {
    ReferenceCollectionCache.reset();
    sheetRows.clear();
    GoogleSheetsService.sendRowOverride = (sheet, row, id) async {
      sheetRows.add((sheet, row, id));
    };
  });

  tearDown(() => GoogleSheetsService.sendRowOverride = null);

  group('helpers', () {
    test('canChangeReportDate gate', () {
      expect(canChangeReportDate({'role': 'admin'}), isTrue);
      expect(canChangeReportDate({'role': 'owner'}), isTrue);
      expect(
        canChangeReportDate({'role': 'management', 'canEditReports': true}),
        isTrue,
      );
      expect(canChangeReportDate({'role': 'management'}), isFalse);
      expect(
        canChangeReportDate({'role': 'management', 'canEditReports': 'true'}),
        isFalse,
      );
      for (final r in ['supervisor', 'driver', 'technical', null]) {
        expect(
          canChangeReportDate({'role': r, 'canEditReports': true}),
          isFalse,
          reason: '$r',
        );
      }
      expect(canChangeReportDate(null), isFalse);
    });

    test('validateReportDate rejects future and empty, accepts today/past', () {
      final now = DateTime(2026, 12, 8, 23, 59);
      expect(validateReportDate(DateTime(2026, 12, 9), now: now), isNotNull);
      expect(validateReportDate(null, now: now), isNotNull);
      expect(validateReportDate(DateTime(2026, 12, 8, 1), now: now), isNull);
      expect(validateReportDate(DateTime(2025, 1, 1), now: now), isNull);
    });

    test('date key round-trip', () {
      expect(reportDateKey(DateTime(2026, 3, 4)), '2026-03-04');
      expect(parseReportDateKey('2026-03-04'), DateTime(2026, 3, 4));
      expect(parseReportDateKey('bad'), isNull);
      expect(parseReportDateKey(null), isNull);
    });

    test('changeSiteReportDate refuses a supervisor and future dates', () async {
      final db = await _seed('supervisor');
      final ref = db
          .collection('daily_sessions')
          .doc('s1')
          .collection('work_records')
          .doc('r2');
      final data = (await ref.get()).data()!;
      await expectLater(
        changeSiteReportDate(
          db: db,
          ref: ref,
          data: data,
          newDate: _today().subtract(const Duration(days: 1)),
          actorUid: 'uidMe',
          actorName: 'Me',
          actorData: {'role': 'supervisor'},
        ),
        throwsStateError,
      );
      await expectLater(
        changeSiteReportDate(
          db: db,
          ref: ref,
          data: data,
          newDate: _today().add(const Duration(days: 1)),
          actorUid: 'uidMe',
          actorName: 'Me',
          actorData: {'role': 'admin'},
        ),
        throwsArgumentError,
      );
      expect((await ref.get()).data()!['date'], _key(_today()));
    });
  });

  testWidgets('admin changes date: row moves, audit + feed written, no dup', (
    tester,
  ) async {
    final db = await _seed('admin');
    final yesterday = _today().subtract(const Duration(days: 1));
    await _pump(tester, db, pickReturns: yesterday);
    expect(find.text('3 records'), findsOneWidget);
    expect(_rowTexts(tester, 'TRK-ONE').first, isNot(_key(yesterday)));

    await _pressChangeDate(tester, 'r1');
    expect(find.byKey(const ValueKey('change-date-dialog')), findsOneWidget);
    expect(find.text('Old date: ${_key(_today())}'), findsOneWidget);
    expect(find.text('New date: ${_key(yesterday)}'), findsOneWidget);
    expect(find.text('Site: SITE A'), findsOneWidget);
    expect(find.text('Supervisor: SUP ONE'), findsOneWidget);
    // Linked unloading feed + parent work day warnings.
    expect(find.textContaining('unloading-site feed entry'), findsOneWidget);
    expect(find.textContaining("supervisor's work day"), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('change-date-confirm')));
    await _settle(tester);

    final rec = (await db
            .collection('daily_sessions')
            .doc('s1')
            .collection('work_records')
            .doc('r1')
            .get())
        .data()!;
    expect(rec['date'], _key(yesterday));
    expect(rec['previousDate'], _key(_today()));
    expect(rec['dateChangedBy'], 'uidMe');
    expect(rec['dateChangedByName'], 'Me');
    expect(rec['dateChangedAt'], isA<Timestamp>());
    // Other fields untouched.
    expect(rec['truckNumber'], 'TRK-ONE');
    expect(rec['billNumber'], '11');

    final feed = (await db
            .collection('unloading_feed')
            .doc('dump1')
            .collection('loads')
            .doc('r1')
            .get())
        .data()!;
    expect(feed['date'], _key(yesterday));

    // Parent session untouched, sibling record untouched, no new docs.
    expect(
      (await db.collection('daily_sessions').doc('s1').get()).data()!['date'],
      _key(_today()),
    );
    expect(
      (await db.collection('daily_sessions').doc('s1').collection('work_records').get())
          .docs
          .length,
      2,
    );

    expect(find.text('Report date changed to ${_key(yesterday)}.'), findsOneWidget);

    // Refresh (reopen the screen): fake_cloud_firestore does not re-emit
    // collectionGroup streams on update (real Firestore does).
    await _reopen(tester, db);
    // List: same total, one row for TRK-ONE, now on the new day.
    expect(find.text('3 records'), findsOneWidget);
    expect(_rowTexts(tester, 'TRK-ONE').contains(_key(yesterday)), isTrue);
    expect(_rowTexts(tester, 'TRK-ONE').contains(_key(_today())), isFalse);

    // Sheets row updated in place with the new date.
    final sup = sheetRows.where((r) => r.$1 == 'Supervisor_Loads').toList();
    expect(sup, hasLength(1));
    expect(sup.single.$2.first, _key(yesterday));
    expect(sup.single.$3, 'r1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('moving outside the window removes the row from list + totals', (
    tester,
  ) async {
    final db = await _seed('owner');
    final old = _today().subtract(const Duration(days: 40));
    await _pump(tester, db, pickReturns: old);
    expect(find.text('3 records'), findsOneWidget);

    await _pressChangeDate(tester, 'm1');
    expect(find.text('Supervisor: SUP TWO'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('change-date-confirm')));
    await _settle(tester);

    expect(
      (await db.collection('manual_site_reports').doc('m1').get()).data()!['date'],
      _key(old),
    );
    expect(find.text('2 records'), findsOneWidget);
    expect(_rowTexts(tester, 'TRK-MANUAL'), isEmpty);
    expect(await db.collection('manual_site_reports').get().then((s) => s.size), 1);

    // A work_record moved outside the window leaves the list too.
    await _pressChangeDate(tester, 'r2');
    await tester.tap(find.byKey(const ValueKey('change-date-confirm')));
    await _settle(tester);
    await _reopen(tester, db);
    expect(find.text('1 records'), findsOneWidget);
    expect(_rowTexts(tester, 'TRK-TWO'), isEmpty);
    expect(_rowTexts(tester, 'TRK-MANUAL'), isEmpty);
  });

  testWidgets('management with canEditReports can change the date', (tester) async {
    final db = await _seed('management', canEditReports: true);
    final yesterday = _today().subtract(const Duration(days: 1));
    await _pump(tester, db, pickReturns: yesterday);
    await _pressChangeDate(tester, 'r2');
    await tester.tap(find.byKey(const ValueKey('change-date-confirm')));
    await _settle(tester);
    final rec = (await db
            .collection('daily_sessions')
            .doc('s1')
            .collection('work_records')
            .doc('r2')
            .get())
        .data()!;
    expect(rec['date'], _key(yesterday));
    expect(rec['dateChangedBy'], 'uidMe');
  });

  testWidgets('management without canEditReports: action hidden', (tester) async {
    final db = await _seed('management');
    await _pump(tester, db, pickReturns: _today());
    expect(find.text('3 records'), findsOneWidget);
    expect(find.byKey(const ValueKey('change-date-r1')), findsNothing);
    expect(find.byKey(const ValueKey('change-date-m1')), findsNothing);
    expect(find.byTooltip('Change date'), findsNothing);
  });

  testWidgets('supervisor: action hidden', (tester) async {
    final db = await _seed('supervisor', canEditReports: true);
    await _pump(tester, db, pickReturns: _today());
    expect(find.byTooltip('Change date'), findsNothing);
  });

  testWidgets('real date picker cannot go past today', (tester) async {
    final db = await _seed('admin');
    await _pump(tester, db, usePickerOverride: false);
    await _pressChangeDate(tester, 'r1');
    final picker = tester.widget<DatePickerDialog>(find.byType(DatePickerDialog));
    expect(picker.lastDate, _today());
    await tester.tap(find.text('Cancel'));
    await _settle(tester);
    // Cancelled picker = nothing written.
    final rec = (await db
            .collection('daily_sessions')
            .doc('s1')
            .collection('work_records')
            .doc('r1')
            .get())
        .data()!;
    expect(rec['date'], _key(_today()));
    expect(rec.containsKey('dateChangedAt'), isFalse);
  });

  testWidgets('a future date is rejected and nothing is written', (tester) async {
    final db = await _seed('admin');
    await _pump(tester, db, pickReturns: _today().add(const Duration(days: 2)));
    await _pressChangeDate(tester, 'r1');
    expect(find.byKey(const ValueKey('change-date-dialog')), findsNothing);
    expect(find.text('Future dates are not allowed.'), findsOneWidget);
    final rec = (await db
            .collection('daily_sessions')
            .doc('s1')
            .collection('work_records')
            .doc('r1')
            .get())
        .data()!;
    expect(rec['date'], _key(_today()));
  });

  testWidgets('cancel in the confirm dialog writes nothing', (tester) async {
    final db = await _seed('admin');
    await _pump(tester, db, pickReturns: _today().subtract(const Duration(days: 3)));
    await _pressChangeDate(tester, 'r1');
    await tester.tap(find.byKey(const ValueKey('change-date-cancel')));
    await _settle(tester);
    final rec = (await db
            .collection('daily_sessions')
            .doc('s1')
            .collection('work_records')
            .doc('r1')
            .get())
        .data()!;
    expect(rec['date'], _key(_today()));
    expect(rec.containsKey('previousDate'), isFalse);
  });

  for (final size in const [Size(390, 844), Size(1200, 900)]) {
    testWidgets('no overflow at ${size.width.toInt()} px', (tester) async {
      final db = await _seed('admin');
      await _pump(
        tester,
        db,
        size: size,
        pickReturns: _today().subtract(const Duration(days: 1)),
      );
      expect(tester.takeException(), isNull);
      await _pressChangeDate(tester, 'r1');
      expect(find.byKey(const ValueKey('change-date-dialog')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('change-date-confirm')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
    });
  }
}
