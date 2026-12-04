// Service Details: table of every service_records field (All trucks / By
// truck / Per truck), filters, detail sheet, exports (PDF / PNG / Excel /
// CSV content), SERVICE_VIEW gate, Load more, layouts.
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:excel/excel.dart' as xls;
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart' show AppTheme, UserDirectory, TruckOwnership, TruckOwnershipFilter;
import 'package:project_200_machine/service_details.dart';
import 'package:project_200_machine/widgets/data_table_view.dart';
import 'package:project_200_machine/widgets/table_export.dart';

// 2026-12-04 11:30 Asia/Colombo.
final _now = DateTime.utc(2026, 12, 4, 6);
// A Colombo calendar day at 09:30 local.
Timestamp _day(int m, int d, [int y = 2026]) => Timestamp.fromDate(DateTime.utc(y, m, d, 4));

Map<String, dynamic> _r1() => {
      'recordNo': 'SVC-0001',
      'vehicleNumber': 'WP-1111',
      'status': 'APPROVED',
      'scheduleId': 's1',
      'scheduleName': '10K Service',
      'milestoneKm': 10000,
      'doneKm': 10050,
      'currentKm': 10050,
      'lateKm': 50,
      'dueIntervalDays': 180,
      'serviceDate': _day(12, 2),
      'lineResults': [
        {'name': 'ENGINE OIL', 'done': true, 'note': 'synthetic'},
        {'name': 'OIL FILTER', 'done': true, 'note': ''},
        {'name': 'FAN BELT', 'done': false, 'notDoneReason': 'no stock', 'note': ''},
      ],
      'extraItems': [
        {'name': 'WIPER', 'costCents': 150000},
      ],
      'garageName': 'Lanka Motors',
      'garageContactNumber': '0771234567',
      'totalPriceCents': 2500000,
      'note': 'All good',
      'photos': const [],
      'voices': const [],
      'submittedBy': 'uidMech',
      'submittedByName': 'Mech One',
      'submittedAt': Timestamp.fromDate(DateTime.utc(2026, 12, 2, 6)),
      'decidedBy': 'uidAdmin',
      'decidedByName': 'Admin',
      'decidedAt': Timestamp.fromDate(DateTime.utc(2026, 12, 3, 6)),
    };

Map<String, dynamic> _r2() => {
      'recordNo': 'SVC-0002',
      'vehicleNumber': 'WP-2222',
      'status': 'SUBMITTED',
      'scheduleId': 's1',
      'scheduleName': '10K Service',
      'doneKm': 20100,
      'serviceDate': _day(12, 3),
      'lineResults': [
        {'name': 'ENGINE OIL', 'done': true, 'note': ''},
      ],
      'extraItems': const [],
      'garageName': 'Town Garage',
      'totalPriceCents': 1000000,
      'note': 'Needs brake pads, quote "B2", soon',
      'photos': [
        {'url': 'https://example.com/a.jpg'},
      ],
      'voices': const [],
      'submittedBy': 'uidMech',
      'submittedByName': 'Mech One',
      'submittedAt': Timestamp.fromDate(DateTime.utc(2026, 12, 3, 6)),
    };

Map<String, dynamic> _r3() => {
      'recordNo': 'SVC-0003',
      'vehicleNumber': 'WP-1111',
      'status': 'RETURNED',
      'scheduleId': 's2',
      'scheduleName': '5K Check',
      'doneKm': 9000,
      'serviceDate': _day(12, 1),
      'lineResults': const [],
      'extraItems': const [],
      'garageName': '',
      'totalPriceCents': 500000,
      'note': '',
      'returnReason': 'Missing photos',
      'submittedBy': 'uidMech',
      'submittedByName': 'Mech One',
      'decidedBy': 'uidAdmin',
      'decidedByName': 'Admin',
      'decidedAt': Timestamp.fromDate(DateTime.utc(2026, 12, 2, 6)),
    };

Map<String, dynamic> _r4() => {
      'recordNo': 'SVC-0004',
      'vehicleNumber': 'NB-3333',
      'status': 'APPROVED',
      'scheduleId': 's2',
      'scheduleName': '5K Check',
      'doneKm': 5000,
      'serviceDate': _day(11, 20),
      'lineResults': const [],
      'extraItems': const [],
      'garageName': 'Far Garage',
      'totalPriceCents': 700000,
      'note': '',
      'submittedBy': 'uidMech',
      'submittedByName': 'Mech One',
    };

Future<FakeFirebaseFirestore> _fixture({Map<String, dynamic>? userDoc}) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set(userDoc ?? {'name': 'Admin', 'role': 'admin'});
  await db.collection('users').doc('uidMech').set({'name': 'Mech One', 'role': 'field_worker'});
  await db.collection('trucks').doc('t1').set({'truckNumber': 'WP-1111', 'isCompanyTruck': true});
  await db.collection('trucks').doc('t2').set({'truckNumber': 'WP-2222', 'isCompanyTruck': false});
  await db.collection('service_items').doc('s1').set({'name': '10K Service', 'intervalKm': 10000, 'intervalDays': 180});
  await db.collection('service_items').doc('s2').set({'name': '5K Check', 'intervalKm': 5000});
  await db.collection('service_records').doc('r1').set(_r1());
  await db.collection('service_records').doc('r2').set(_r2());
  await db.collection('service_records').doc('r3').set(_r3());
  await db.collection('service_records').doc('r4').set(_r4());
  final ev = db.collection('service_records').doc('r1').collection('events');
  await ev.add({'action': 'SUBMITTED', 'actorUid': 'uidMech', 'actorName': 'Mech One', 'at': Timestamp.fromDate(DateTime.utc(2026, 12, 2, 6)), 'summary': 'SVC-0001 submitted by Mech One'});
  await ev.add({'action': 'APPROVED', 'actorUid': 'uidAdmin', 'actorName': 'Admin', 'at': Timestamp.fromDate(DateTime.utc(2026, 12, 3, 6)), 'summary': 'SVC-0001 approved'});
  return db;
}

const _schedules = {
  's1': ServiceScheduleInfo(name: '10K Service', intervalKm: 10000, intervalDays: 180),
  's2': ServiceScheduleInfo(name: '5K Check', intervalKm: 5000),
};
const _own = {'WP1111': TruckOwnership.company, 'WP2222': TruckOwnership.private};

List<ServiceDetailRow> _rows() => [
      buildServiceDetailRow('r1', _r1(), ownershipByKey: _own, schedules: _schedules),
      buildServiceDetailRow('r2', _r2(), ownershipByKey: _own, schedules: _schedules),
      buildServiceDetailRow('r3', _r3(), ownershipByKey: _own, schedules: _schedules),
      buildServiceDetailRow('r4', _r4(), ownershipByKey: _own, schedules: _schedules),
    ];

String _nameOf(String? uid, String? stored) => stored ?? uid ?? '-';

const _allColumnLabels = [
  'Date', 'Truck', 'Record', 'Company / Private', 'Service type', 'Status', 'Km at service', 'Milestone km',
  'Late by km', 'Next due km', 'Next due date', 'Garage / technician', 'Garage contact', 'Items', 'Optional items',
  'Optional cost', 'Tests', 'Total cost', 'Notes', 'Submitted by', 'Submitted at', 'Approved / decided by',
  'Decided at', 'Approval / return note', 'Photos / voice',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(() {
    UserDirectory.reset();
    ServiceDetailsScreen.deliverOverride = null;
  });

  group('logic', () {
    test('date range presets are Asia/Colombo days', () {
      final m = serviceDateRange(ServiceRangePreset.thisMonth, _now);
      expect(m.label, 'This month (2026-12-01 to 2026-12-31)');
      expect(m.start, DateTime.utc(2026, 11, 30, 18, 30));
      expect(serviceDateRange(ServiceRangePreset.lastMonth, _now).label, 'Last month (2026-11-01 to 2026-11-30)');
      expect(serviceDateRange(ServiceRangePreset.last3Months, _now).label, 'Last 3 months (2026-10-01 to 2026-12-31)');
      expect(serviceDateRange(ServiceRangePreset.thisYear, _now).label, 'This year (2026-01-01 to 2026-12-31)');
      final all = serviceDateRange(ServiceRangePreset.allTime, _now);
      expect(all.start, isNull);
      expect(all.label, 'All time');
      expect(
        serviceDateRange(ServiceRangePreset.custom, _now, from: DateTime(2026, 11, 5), to: DateTime(2026, 11, 7)).label,
        'Custom (2026-11-05 to 2026-11-07)',
      );
    });

    test('row: every field, next due, ownership', () {
      final r = _rows().first;
      expect(r.truck, 'WP-1111');
      expect(r.ownership, TruckOwnership.company);
      expect(r.nextDueKm, 20000); // milestone 10000 + interval 10000
      expect(r.nextDueDate, _day(12, 2).toDate().add(const Duration(days: 180)));
      expect(r.itemsText, '3 (1 not done)');
      expect(r.optionalText, '1: WIPER');
      expect(_rows()[3].ownership, TruckOwnership.notSet);
      final cols = serviceDetailColumns(nameOf: _nameOf);
      expect([for (final c in cols) c.label], _allColumnLabels);
      final v = {for (final c in cols) c.label: c.exportValue!(r)};
      expect(v['Date'], '2026-12-02');
      expect(v['Km at service'], '10050');
      expect(v['Late by km'], '50');
      expect(v['Next due km'], '20000');
      expect(v['Garage / technician'], 'Lanka Motors');
      expect(v['Optional cost'], 'Rs. 1,500.00');
      expect(v['Total cost'], 'Rs. 25,000.00');
      expect(v['Tests'], 'None recorded');
      expect(v['Submitted by'], 'Mech One');
      expect(v['Approved / decided by'], 'Admin');
      expect(v['Decided at'], '2026-12-03 11:30');
      expect({for (final c in cols) c.label: c.exportValue!(_rows()[1])}['Photos / voice'], '1 photo');
      expect({for (final c in cols) c.label: c.exportValue!(_rows()[2])}['Approval / return note'], 'Missing photos');
    });

    test('filters: truck, status, ownership, type, search; totals', () {
      final rows = _rows();
      List<String> ids(ServiceDetailFilters f) => [for (final r in filterServiceDetailRows(rows, f)) r.id];
      expect(ids(const ServiceDetailFilters(trucks: {'wp 1111'})), ['r1', 'r3']);
      expect(ids(const ServiceDetailFilters(status: 'APPROVED')), ['r1', 'r4']);
      expect(ids(const ServiceDetailFilters(ownership: TruckOwnershipFilter.private)), ['r2']);
      expect(ids(const ServiceDetailFilters(ownership: TruckOwnershipFilter.notSet)), ['r4']);
      expect(ids(const ServiceDetailFilters(serviceType: '5K Check')), ['r3', 'r4']);
      expect(ids(const ServiceDetailFilters(search: 'fan belt')), ['r1']);
      expect(ids(const ServiceDetailFilters(search: 'town')), ['r2']);
      expect(serviceTotalsText(rows), '4 services · Total Rs. 47,000.00');
    });

    test('truck by truck summary: counts, totals, last, next due from approved only', () {
      final s = buildServiceTruckSummaries(_rows());
      expect([for (final x in s) x.truck], ['NB-3333', 'WP-1111', 'WP-2222']);
      final wp1 = s[1];
      expect(wp1.count, 2);
      expect(wp1.totalCents, 3000000);
      expect(wp1.last!.id, 'r1');
      expect(wp1.nextDueKm, 20000); // r3 RETURNED is ignored
      expect(s[2].nextDueKm, isNull); // only a SUBMITTED record
      expect(s[2].pendingCount, 1);
    });
  });

  group('exports', () {
    final filters = describeServiceFilters(
      rangeLabel: 'This month (2026-12-01 to 2026-12-31)',
      f: const ServiceDetailFilters(status: 'APPROVED'),
    );

    test('current view: all columns, filter header, totals; Excel + CSV content', () {
      final rows = filterServiceDetailRows(_rows(), const ServiceDetailFilters(status: 'APPROVED'));
      final b = buildServiceViewExport(
          rows: rows, nameOf: _nameOf, filters: filters, generatedBy: 'Admin (admin)', now: DateTime(2026, 12, 4, 11, 30));
      expect(b.table.headers, _allColumnLabels);
      expect(b.table.rows.length, 2);
      expect(b.table.largePage, isTrue);
      final head = b.table.headerLines.join('\n');
      expect(head, contains('Trucks: All trucks'));
      expect(head, contains('Date range: This month (2026-12-01 to 2026-12-31)'));
      expect(head, contains('Status: APPROVED'));
      expect(head, contains('Generated by: Admin (admin)'));
      expect(head, contains('Totals: 2 services · Total Rs. 32,000.00'));

      final sheet = b.sheets.single;
      expect(sheet.rows.last.first, 'TOTAL (2)');
      expect(sheet.rows.last[_allColumnLabels.indexOf('Total cost')], 'Rs. 32,000.00');

      final book = xls.Excel.decodeBytes(renderTableXlsx(b.sheets, headerLines: b.headerLines));
      final s = book.tables['Services']!;
      final cells = [for (final r in s.rows) [for (final c in r) c?.value?.toString() ?? '']];
      expect(cells.first.first, 'Service Details');
      final headerIdx = cells.indexWhere((r) => r.isNotEmpty && r.first == 'Date');
      expect(cells[headerIdx], _allColumnLabels);
      expect(cells[headerIdx + 1][1], 'WP-1111');
      expect(cells.last.first, 'TOTAL (2)');

      final csv = renderTableCsv(b.sheets, headerLines: b.headerLines);
      expect(csv, contains(_allColumnLabels.join(',')));
      expect(csv, contains('Status: APPROVED'));
      expect(csv.split('\n').where((l) => l.startsWith('2026-12-02,WP-1111,SVC-0001')).length, 1);
    });

    test('CSV quotes commas and quotes', () {
      final b = buildServiceViewExport(
          rows: [_rows()[1]], nameOf: _nameOf, filters: const [], generatedBy: '-', now: DateTime(2026, 12, 4));
      expect(renderTableCsv(b.sheets), contains('"Needs brake pads, quote ""B2"", soon"'));
    });

    test('all trucks by truck: summary + one section per truck with subtotal', () {
      final b = buildServiceByTruckExport(
          rows: _rows(), nameOf: _nameOf, filters: filters, generatedBy: '-', now: DateTime(2026, 12, 4));
      expect(b.table.headers.first, 'Truck');
      expect(b.table.rows.length, 3);
      expect(b.table.sections.length, 3);
      final wp1 = b.table.sections.firstWhere((s) => s.title.startsWith('WP-1111'));
      expect(wp1.title, contains('2 services - subtotal Rs. 30,000.00'));
      expect(wp1.tables.single.rows.length, 2);
      expect(wp1.tables.single.headers, isNot(contains('Truck')));
      expect([for (final s in b.sheets) s.name], ['By truck', 'Services']);
      expect(b.sheets[0].rows.last.first, 'TOTAL');
      expect(b.sheets[1].headers, _allColumnLabels);
      // Services sheet grouped by truck.
      expect([for (final r in b.sheets[1].rows.take(4)) r[1]], ['NB-3333', 'WP-1111', 'WP-1111', 'WP-2222']);
    });

    test('per truck: rows + item lines + approval history', () {
      final rows = [_rows()[0], _rows()[2]];
      final b = buildServiceTruckExport(
        truck: 'WP-1111',
        rows: rows,
        nameOf: _nameOf,
        eventsById: {
          'r1': [ServiceEvent('APPROVED', 'uidAdmin', 'Admin', DateTime.utc(2026, 12, 3, 6), 'ok')],
          'r3': null,
        },
        filters: describeServiceFilters(rangeLabel: 'All dates', f: const ServiceDetailFilters(), truck: 'WP-1111'),
        generatedBy: '-',
        now: DateTime(2026, 12, 4),
      );
      expect(b.table.headers, isNot(contains('Truck')));
      expect(b.table.headerLines.join('\n'), contains('Truck: WP-1111 (Company)'));
      expect(b.table.headerLines.join('\n'), contains('Trucks: WP-1111'));
      final s1 = b.table.sections.first;
      expect(s1.tables[0].rows, [
        ['Done', 'ENGINE OIL', '-', 'synthetic', '-'],
        ['Done', 'OIL FILTER', '-', '-', '-'],
        ['NOT done', 'FAN BELT', 'no stock', '-', '-'],
        ['Optional', 'WIPER', '-', '-', 'Rs. 1,500.00'],
      ]);
      expect(s1.tables[1].rows.single, ['2026-12-03 11:30', 'APPROVED', 'Admin', 'ok']);
      expect(b.table.sections[1].tables[1].emptyText, 'Could not be loaded');
      expect([for (final s in b.sheets) s.name], ['Services', 'Items', 'Approval history']);
      expect(b.sheets[1].headers, kServiceItemLineHeaders);
      expect(b.sheets[1].rows.length, 4);
      expect(b.sheets[2].rows.single.first, 'SVC-0001');
    });

    test('pager loadAll stops at the cap and reports it', () async {
      final db = await _fixture();
      final p = ServiceRecordsPager(db, pageSize: 2);
      expect(await p.loadAll(cap: 2), isTrue);
      expect(p.docs.length, 2);
      expect(await p.loadAll(cap: 100), isFalse);
      expect(p.docs.length, 4);
      expect([for (final d in p.docs) d.id], ['r2', 'r1', 'r3', 'r4']);
    });
  });

  group('screen', () {
    Future<void> settle(WidgetTester tester, [int n = 12]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<FakeFirebaseFirestore> pump(WidgetTester tester, Size size,
        {Map<String, dynamic>? userDoc, int pageSize = kServiceDetailsPageSize, FakeFirebaseFirestore? db}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final fdb = db ?? await _fixture(userDoc: userDoc);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: ServiceDetailsScreen(
          firestoreOverride: fdb,
          currentUidOverride: 'uidAdmin',
          nowOverride: () => _now,
          pageSize: pageSize,
        ),
      ));
      await settle(tester);
      return fdb;
    }

    String totals(WidgetTester tester) => tester.widget<Text>(find.byKey(const ValueKey('svc-totals'))).data!;

    Future<void> menu(WidgetTester tester, String button, String item) async {
      await tester.ensureVisible(find.byKey(ValueKey(button)));
      await settle(tester, 3);
      await tester.tap(find.byKey(ValueKey(button)));
      await settle(tester, 5);
      await tester.tap(find.byKey(ValueKey(item)).last);
      await settle(tester);
    }

    testWidgets('table: this month rows, every column, totals, filters', (tester) async {
      await pump(tester, const Size(1400, 900));
      expect(tester.takeException(), isNull);
      expect(totals(tester), '3 services · Total Rs. 40,000.00');
      final table = tester.widget<DataTableView<ServiceDetailRow>>(find.byType(DataTableView<ServiceDetailRow>));
      expect([for (final c in table.columns) c.label], _allColumnLabels);
      expect(table.rows.map((r) => r.id).toSet(), {'r1', 'r2', 'r3'});

      await menu(tester, 'svc-filter-status', 'svc-status-APPROVED');
      expect(totals(tester), '1 service · Total Rs. 25,000.00');
      await menu(tester, 'svc-filter-status', 'svc-status-ALL');

      await menu(tester, 'svc-filter-owner', 'svc-owner-private');
      expect(totals(tester), '1 service · Total Rs. 10,000.00');
      await menu(tester, 'svc-filter-owner', 'svc-owner-all');

      await menu(tester, 'svc-filter-type', 'svc-type-5K Check');
      expect(totals(tester), '1 service · Total Rs. 5,000.00');
      await menu(tester, 'svc-filter-type', 'svc-type-ALL');

      await tester.enterText(find.byKey(const ValueKey('svc-search')), 'fan belt');
      await settle(tester, 3);
      expect(totals(tester), '1 service · Total Rs. 25,000.00');
      await tester.enterText(find.byKey(const ValueKey('svc-search')), '');
      await settle(tester, 3);

      await tester.tap(find.byKey(const ValueKey('svc-filter-trucks')));
      await settle(tester, 5);
      await tester.tap(find.byKey(const ValueKey('svc-truck-option-WP-1111')));
      await tester.tap(find.byKey(const ValueKey('svc-truck-picker-done')));
      await settle(tester);
      expect(totals(tester), '2 services · Total Rs. 30,000.00');

      // Last month: a new date-ranged query.
      await menu(tester, 'svc-filter-range', 'svc-range-lastMonth');
      await tester.tap(find.byKey(const ValueKey('svc-filter-trucks')));
      await settle(tester, 5);
      await tester.tap(find.byKey(const ValueKey('svc-truck-picker-all')));
      await settle(tester);
      expect(totals(tester), '1 service · Total Rs. 7,000.00');
      expect(tester.takeException(), isNull);
    });

    testWidgets('detail sheet: every field, items, optional, tests, approval history', (tester) async {
      await pump(tester, const Size(1400, 900));
      await tester.tap(find.text('SVC-0001').first);
      await settle(tester);
      final sheet = find.byKey(const ValueKey('svc-detail-sheet'));
      expect(sheet, findsOneWidget);
      for (final k in [
        'Record', 'Truck', 'Company / Private', 'Service type', 'Status', 'Service date', 'Km at service',
        'Milestone km', 'Late by km', 'Next due km', 'Next due date', 'Garage / technician', 'Garage contact',
        'Submitted by', 'Submitted at', 'Approved / decided by', 'Decided at', 'Approval / return note', 'Total cost',
      ]) {
        expect(find.descendant(of: sheet, matching: find.byKey(ValueKey('svc-detail-field-$k'))), findsOneWidget, reason: k);
      }
      expect(find.descendant(of: sheet, matching: find.text('0771234567')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('20000')), findsOneWidget);
      expect(find.text('Items done (2)'), findsOneWidget);
      expect(find.text('Items NOT done (1)'), findsOneWidget);
      expect(find.text('Optional items (1)'), findsOneWidget);
      expect(find.text('Tests / checks'), findsOneWidget);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('svc-detail-event-1')), 200,
          scrollable: find.descendant(of: sheet, matching: find.byType(Scrollable)).first);
      expect(find.text('SUBMITTED · Mech One'), findsOneWidget);
      expect(find.text('APPROVED · Admin'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('by truck summary taps through to the per-truck table + header', (tester) async {
      await pump(tester, const Size(1200, 900));
      await tester.tap(find.byKey(const ValueKey('svc-tab-summary')));
      await settle(tester);
      final st = tester.widget<DataTableView<ServiceTruckSummary>>(find.byType(DataTableView<ServiceTruckSummary>));
      expect([for (final s in st.rows) s.truck], ['WP-1111', 'WP-2222']);
      await tester.tap(find.text('WP-1111').last);
      await settle(tester);
      String stat(String k) => tester
          .widgetList<Text>(find.descendant(of: find.byKey(ValueKey('svc-truck-stat-$k')), matching: find.byType(Text)))
          .last
          .data!;
      expect(stat('count'), '2');
      expect(stat('total'), 'Rs. 30,000.00');
      expect(stat('last'), '2026-12-02 · 10050 km');
      expect(stat('next'), '20000 km · 2027-05-31');
      final t = tester.widget<DataTableView<ServiceDetailRow>>(find.byType(DataTableView<ServiceDetailRow>));
      expect(t.columns.map((c) => c.label), isNot(contains('Truck')));
      expect(t.rows.map((r) => r.id).toList(), ['r1', 'r3']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('exports: current view, all trucks by truck, per truck (with items)', (tester) async {
      final got = <String, ServiceExportBundle>{};
      ServiceDetailsScreen.deliverOverride = (f, b) async => got[f] = b;
      await pump(tester, const Size(1200, 900));
      await menu(tester, 'svc-filter-status', 'svc-status-APPROVED');
      await menu(tester, 'svc-export', 'svc-export-view:xlsx');
      final view = got['xlsx']!;
      expect(view.table.headers, _allColumnLabels);
      expect(view.table.rows.length, 1);
      expect(view.headerLines.join('\n'), contains('Status: APPROVED'));
      expect(view.headerLines.join('\n'), contains('Date range: This month (2026-12-01 to 2026-12-31)'));
      expect(view.headerLines.join('\n'), contains('Generated by: Admin (admin)'));

      await menu(tester, 'svc-filter-status', 'svc-status-ALL');
      await menu(tester, 'svc-export', 'svc-export-trucks:pdf');
      expect(got['pdf']!.table.sections.length, 2);

      await tester.tap(find.byKey(const ValueKey('svc-tab-truck')));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('svc-per-truck-pick')));
      await settle(tester, 5);
      await tester.tap(find.byKey(const ValueKey('svc-truck-option-WP-1111')));
      await settle(tester);
      await menu(tester, 'svc-export', 'svc-export-truck:csv');
      final truck = got['csv']!;
      expect([for (final s in truck.sheets) s.name], ['Services', 'Items', 'Approval history']);
      expect(truck.sheets[1].rows.length, 4);
      expect(truck.sheets[2].rows.length, 2);
      expect(find.byKey(const ValueKey('svc-export-progress')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('load more pages the query', (tester) async {
      await pump(tester, const Size(1200, 900), pageSize: 2);
      expect(totals(tester), '2 services · Total Rs. 35,000.00');
      expect(find.byKey(const ValueKey('svc-load-more')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('svc-load-more')));
      await settle(tester);
      expect(totals(tester), '3 services · Total Rs. 40,000.00');
      expect(find.byKey(const ValueKey('svc-load-more')), findsNothing);
    });

    testWidgets('permissions: SERVICE_VIEW only', (tester) async {
      await pump(tester, const Size(1200, 900), userDoc: {'name': 'Tech', 'role': 'technical'});
      expect(find.byKey(const ValueKey('svc-no-access')), findsOneWidget);
    });
    testWidgets('permissions: management without SERVICE_VIEW has no access', (tester) async {
      await pump(tester, const Size(1200, 900), userDoc: {'name': 'Mgr', 'role': 'management'});
      expect(find.byKey(const ValueKey('svc-no-access')), findsOneWidget);
    });
    testWidgets('permissions: SERVICE_VIEW grants access', (tester) async {
      await pump(tester, const Size(1200, 900), userDoc: {
        'name': 'Mgr',
        'role': 'management',
        'repairPermissions': ['SERVICE_VIEW'],
      });
      expect(find.byKey(const ValueKey('svc-no-access')), findsNothing);
      expect(totals(tester), '3 services · Total Rs. 40,000.00');
    });

    for (final size in const [Size(390, 844), Size(768, 1024), Size(1200, 900), Size(390, 420), Size(1200, 330), Size(768, 260)]) {
      final label = '${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('no overflow on every tab at $label', (tester) async {
        await pump(tester, size);
        expect(tester.takeException(), isNull);
        final phone = size.width < 600;
        expect(find.byKey(const ValueKey('svc-filters-button')), phone ? findsOneWidget : findsNothing);
        expect(find.byKey(const ValueKey('svc-card-list')), phone ? findsOneWidget : findsNothing);
        if (phone) {
          await tester.tap(find.byKey(const ValueKey('svc-filters-button')));
          await settle(tester);
          expect(find.byKey(const ValueKey('svc-filters-sheet')), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.tapAt(const Offset(5, 5));
          await settle(tester);
        }
        for (final tab in ['svc-tab-summary', 'svc-tab-truck']) {
          await tester.tap(find.byKey(ValueKey(tab)));
          await settle(tester);
          expect(tester.takeException(), isNull, reason: tab);
        }
        await tester.tap(find.byKey(const ValueKey('svc-per-truck-pick')));
        await settle(tester, 5);
        await tester.tap(find.byKey(const ValueKey('svc-truck-option-WP-1111')));
        await settle(tester);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('svc-truck-header')), findsOneWidget);
      });
    }

    testWidgets('PNG / PDF renderers accept the wide export', (tester) async {
      final b = buildServiceViewExport(
          rows: _rows(), nameOf: _nameOf, filters: const [], generatedBy: '-', now: DateTime(2026, 12, 4));
      expect(renderTableExportPng(b.table).length, greaterThan(1000));
      final pdf = await tester.runAsync(() => renderTableExportPdf(b.table));
      expect(latin1.decode(pdf!.sublist(0, 5)), '%PDF-');
    });
  });
}
