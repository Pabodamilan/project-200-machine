// Approval Center ALL (TABLE) tab, Repair History "REPAIRS + SERVICES"
// table, the sectioned ServiceApprovalDetailScreen, and summary / detailed
// PDF exports built on the shared table_export helper.
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';
import 'package:project_200_machine/widgets/data_table_view.dart';
import 'package:project_200_machine/widgets/table_export.dart';

Timestamp _ts(int y, int m, int d, [int h = 9]) => Timestamp.fromDate(DateTime(y, m, d, h));

Map<String, dynamic> _serviceFull() => {
      'recordNo': 'SVC-0001',
      'vehicleNumber': 'WP-1234',
      'status': 'SUBMITTED',
      'scheduleId': 'sch1',
      'scheduleName': '10,000 KM SERVICE',
      'milestoneKm': 10000,
      'doneKm': 10150,
      'currentKm': 10150,
      'lateKm': 150,
      'serviceDate': _ts(2026, 11, 20),
      'lineResults': [
        {'itemId': 'a', 'name': 'ENGINE OIL CHANGE', 'done': true, 'notDoneReason': null, 'note': 'SHELL 15W40'},
        {'itemId': 'b', 'name': 'OIL FILTER', 'done': true, 'notDoneReason': null, 'note': ''},
        {'itemId': 'c', 'name': 'AIR FILTER', 'done': false, 'notDoneReason': 'OUT OF STOCK', 'note': ''},
      ],
      'extraItems': [
        {'name': 'WIPER BLADES', 'costCents': 250000},
        {'name': 'COOLANT TOP UP', 'costCents': 0},
      ],
      'garageName': 'CITY MOTORS',
      'garageContactNumber': '0771234567',
      'totalPriceCents': 1850000,
      'note': 'BRAKES SOUND OK',
      'photos': const [],
      'voices': const [],
      'submittedBy': 'uidMech',
      'submittedByName': 'Mechanic Mike',
      'submittedAt': _ts(2026, 11, 20, 15),
    };

Map<String, dynamic> _serviceApprovedNoExtras() => {
      'recordNo': 'SVC-0002',
      'vehicleNumber': 'WP-1234',
      'status': 'APPROVED',
      'scheduleName': '',
      'serviceDate': _ts(2026, 10, 1),
      'doneKm': 9000,
      'lineResults': const [],
      'items': [
        {'itemName': 'GREASE'},
      ],
      'extraItems': const [],
      'garageName': 'TOWN GARAGE',
      'totalPriceCents': 500000,
      'note': '',
      'submittedBy': 'uidMech',
      'submittedByName': 'Mechanic Mike',
      'submittedAt': _ts(2026, 10, 1, 12),
      'decidedBy': 'uidAdmin',
      'decidedByName': 'Admin Alice',
      'decidedAt': _ts(2026, 10, 2),
    };

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin Alice', 'role': 'admin'});
  await db.collection('users').doc('uidMech').set({'name': 'Mechanic Mike', 'role': 'field_worker'});
  await db.collection('users').doc('uidTech').set({'name': 'Tech Tom', 'role': 'field_worker'});
  await db.collection('settings').doc('repair_workflow').set({
    'managerApprovalLimit': 100000,
    'multiQuotationThreshold': 50000,
    'multiQuotationMinCount': 2,
    'testModeAllowSameUser': false,
  });
  await db.collection('repairs').doc('r1').set({
    'code': 'REP-0001',
    'vehicleNumber': 'WP-1234',
    'categoryCode': 'BRK',
    'categoryName': 'BRAKES',
    'description': 'BRAKE PADS WORN',
    'status': 'DONE_PENDING_APPROVAL',
    'reportedBy': 'uidMech',
    'reportedByName': 'Mechanic Mike',
    'reportedAt': _ts(2026, 11, 25),
    'doneBy': 'uidTech',
    'doneAt': _ts(2026, 11, 26),
    'technicalNote': 'REPLACED FRONT PADS',
    'garageName': 'CITY MOTORS',
    'costCents': 1200000,
    'partsUsed': [
      {'name': 'BRAKE PAD SET', 'qty': 2, 'priceCents': 450000, 'whereBought': 'AUTO PARTS'},
    ],
  });
  await db.collection('repairs').doc('r2').set({
    'code': 'REP-0002',
    'vehicleNumber': 'WP-2222',
    'categoryName': 'ELECTRICAL',
    'description': 'HEADLIGHT FUSE',
    'status': 'COMPLETED',
    'reportedBy': 'uidMech',
    'reportedAt': _ts(2026, 11, 10),
    'doneBy': 'uidTech',
    'doneAt': _ts(2026, 11, 11),
    'completedBy': 'uidAdmin',
    'completedAt': _ts(2026, 11, 12),
    'costCents': 30000,
  });
  // Not in the approval flow yet -> not in the Approval Center table.
  await db.collection('repairs').doc('r3').set({
    'code': 'REP-0003',
    'vehicleNumber': 'WP-3333',
    'description': 'NEW REPORT',
    'status': 'REPORTED',
    'reportedAt': _ts(2026, 11, 27),
  });
  await db.collection('service_records').doc('s1').set(_serviceFull());
  await db.collection('service_records').doc('s2').set(_serviceApprovedNoExtras());
  return db;
}

String _name(String? uid, String? stored) => stored ?? {
      'uidAdmin': 'Admin Alice',
      'uidMech': 'Mechanic Mike',
      'uidTech': 'Tech Tom',
    }[uid] ?? '-';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  Future<void> settle(WidgetTester tester, [int n = 12]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  void surface(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  group('models', () {
    test('ServiceRecordDetails groups every saved field', () {
      final d = ServiceRecordDetails.fromData(_serviceFull());
      expect(d.itemsDone.map((e) => e.name), ['ENGINE OIL CHANGE', 'OIL FILTER']);
      expect(d.itemsDone.first.note, 'SHELL 15W40');
      expect(d.itemsNotDone.single.reason, 'OUT OF STOCK');
      expect(d.optionalItems.map((e) => e.name), ['WIPER BLADES', 'COOLANT TOP UP']);
      expect(d.optionalTotalCents, 250000);
      expect(d.doneByName, 'Mechanic Mike');
      expect(d.km, 10150);
      expect(d.summary, '2 done · 1 not done · 2 optional');
      // Legacy flat `items` list still readable.
      final legacy = ServiceRecordDetails.fromData(_serviceApprovedNoExtras());
      expect(legacy.itemsDone.single.name, 'GREASE');
      expect(legacy.optionalItems, isEmpty);
      expect(legacy.scheduleLabel, 'On-demand');
    });

    test('MaintenanceRow status / decision and newest-first mix', () {
      final rows = [
        MaintenanceRow.service('s2', _serviceApprovedNoExtras()),
        MaintenanceRow.repair('r1', {
          'code': 'REP-1',
          'status': 'DONE_PENDING_APPROVAL',
          'reportedAt': _ts(2026, 11, 25),
        }),
        MaintenanceRow.service('s1', _serviceFull()),
      ]..sort(compareMaintenanceNewestFirst);
      expect(rows.map((r) => r.code), ['REP-1', 'SVC-0001', 'SVC-0002']);
      expect(rows[0].statusLabel, MaintenanceStatus.pending);
      expect(rows[2].statusLabel, MaintenanceStatus.approved);
      expect(rows[2].decidedByStoredName, 'Admin Alice');
      expect(filterMaintenanceRows(rows, type: MaintenanceType.service).length, 2);
      expect(filterMaintenanceRows(rows, search: 'wp1234').length, 2);
      expect(filterMaintenanceRows(rows, status: MaintenanceStatus.approved).single.code, 'SVC-0002');
    });
  });

  group('exports', () {
    final rows = [
      MaintenanceRow.repair('r1', {
        'code': 'REP-0001',
        'vehicleNumber': 'WP-1234',
        'categoryName': 'BRAKES',
        'description': 'BRAKE PADS WORN',
        'status': 'COMPLETED',
        'reportedAt': _ts(2026, 11, 25),
        'technicalNote': 'REPLACED FRONT PADS',
        'completedBy': 'uidAdmin',
        'completedAt': _ts(2026, 11, 27),
        'costCents': 1200000,
        'partsUsed': [
          {'name': 'BRAKE PAD SET', 'qty': 2, 'priceCents': 450000, 'whereBought': 'AUTO PARTS'},
        ],
      }),
      MaintenanceRow.service('s1', _serviceFull()),
      MaintenanceRow.service('s2', _serviceApprovedNoExtras()),
    ];

    test('summary + detailed: header, truck, generated by, service items', () async {
      final summary = buildTableExport<MaintenanceRow>(
        title: 'Truck Repair & Service History',
        columns: maintenanceTableColumns(kTruckHistoryTableColumns, nameOf: _name),
        rows: rows,
        generatedBy: 'Admin Alice (admin)',
        filters: const ['Type: SERVICE'],
        now: DateTime(2026, 11, 28, 10, 5),
        timeZoneLabel: 'Asia/Colombo',
        extraHeaderLines: const ['Truck: WP-1234'],
      );
      expect(summary.headerLines.first, 'Truck Repair & Service History');
      expect(summary.headerLines, contains('Truck: WP-1234'));
      expect(summary.headerLines, contains('Generated: 2026-11-28 10:05 (Asia/Colombo)'));
      expect(summary.headerLines, contains('Generated by: Admin Alice (admin)'));
      expect(summary.headerLines, contains('Filters: Type: SERVICE'));
      expect(summary.headers, [
        'Date', 'Type', 'Code', 'Description / Summary', 'Status', 'Km',
        'Garage / Done by', 'Amount', 'Approved by', 'Approved date',
      ]);
      expect(summary.rows[0][1], 'Repair');
      expect(summary.rows[0][8], 'Admin Alice');
      expect(summary.rows[1][3], contains('2 done · 1 not done · 2 optional'));
      expect(summary.landscape, isTrue);

      final sections = buildMaintenanceDetailSections(rows, nameOf: _name);
      expect(sections.length, 3);
      final svc = sections[1];
      expect(svc.title, contains('SERVICE SVC-0001 - WP-1234'));
      expect(svc.lines.join('\n'), contains('Done by: Mechanic Mike'));
      expect(svc.lines.join('\n'), contains('Notes: BRAKES SOUND OK'));
      final done = svc.tables.firstWhere((t) => t.title == 'Items done');
      expect(done.rows.map((r) => r.first), ['ENGINE OIL CHANGE', 'OIL FILTER']);
      expect(svc.tables.firstWhere((t) => t.title == 'Items NOT done').rows.single, contains('OUT OF STOCK'));
      expect(svc.tables.firstWhere((t) => t.title == 'Optional items').rows.first, ['WIPER BLADES', isNotEmpty]);
      // No optional items -> empty table, rendered as "None".
      final none = sections[2].tables.firstWhere((t) => t.title == 'Optional items');
      expect(none.rows, isEmpty);
      expect(none.emptyText, 'None');
      final rep = sections[0];
      expect(rep.lines.join('\n'), contains('Work done: REPLACED FRONT PADS'));
      expect(rep.tables.single.rows.single, ['BRAKE PAD SET', '2', isNotEmpty, 'AUTO PARTS']);

      final detailed = buildTableExport<MaintenanceRow>(
        title: 'Truck Repair & Service History (Detailed)',
        columns: maintenanceTableColumns(kTruckHistoryTableColumns, nameOf: _name),
        rows: rows,
        generatedBy: 'Admin Alice (admin)',
        now: DateTime(2026, 11, 28, 10, 5),
        sections: sections,
      );
      final summaryPdf = await renderTableExportPdf(summary);
      final detailedPdf = await renderTableExportPdf(detailed);
      expect(ascii.decode(summaryPdf.sublist(0, 5)), '%PDF-');
      expect(ascii.decode(detailedPdf.sublist(0, 5)), '%PDF-');
      expect(detailedPdf.length, greaterThan(summaryPdf.length));
    });

    test('many records -> detailed PDF still renders (multi-page)', () async {
      final many = [for (var i = 0; i < 60; i++) MaintenanceRow.service('s$i', _serviceFull())];
      final e = buildTableExport<MaintenanceRow>(
        title: 'Approval Center (Detailed)',
        columns: maintenanceTableColumns(kApprovalCenterTableColumns, nameOf: _name),
        rows: many,
        generatedBy: 'x',
        sections: buildMaintenanceDetailSections(many, nameOf: _name),
      );
      final bytes = await renderTableExportPdf(e);
      expect(ascii.decode(bytes.sublist(0, 5)), '%PDF-');
      expect(latin1.decode(bytes, allowInvalid: true), contains('/Count'));
    });
  });

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';

    testWidgets('Approval Center ALL (TABLE): rows, columns, search, filters, actions ($label)',
        (tester) async {
      surface(tester, size);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: ApprovalCenterScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin'),
      ));
      await settle(tester);
      await tester.ensureVisible(find.byKey(const ValueKey('approval-center-table-tab')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('approval-center-table-tab')));
      await settle(tester);
      expect(tester.takeException(), isNull);

      final table = find.byType(DataTableView<MaintenanceRow>);
      expect(table, findsOneWidget);
      final view = tester.widget<DataTableView<MaintenanceRow>>(table);
      expect(view.columns.map((c) => c.label).toList(), [
        'Code', 'Type', 'Truck', 'Category / Schedule', 'Description / Summary', 'Requested by',
        'Requested date', 'Amount', 'Status', 'Approved / decided by', 'Decision date', 'Actions',
      ]);
      expect(view.pinnedColumns, 1);
      expect(view.pageSize, 25);
      // r3 (REPORTED) not in the approval flow; pending first.
      expect(view.rows.map((r) => r.code).toList(), ['REP-0001', 'SVC-0001', 'REP-0002', 'SVC-0002']);

      // Same APPROVE / RETURN as the REPAIRS tab; confirm dialog unchanged.
      expect(find.widgetWithText(ElevatedButton, 'APPROVE'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'RETURN'), findsOneWidget);
      await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'APPROVE'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton, 'APPROVE'));
      await tester.pumpAndSettle();
      expect(find.text('Approve Repair?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect((await db.collection('repairs').doc('r1').get()).data()!['status'], 'DONE_PENDING_APPROVAL');
      expect(find.byKey(const ValueKey('approval-table-review-s1')), findsOneWidget);

      // Status filter.
      await tester.tap(find.byKey(const ValueKey('dtv-filter-APPROVED')));
      await settle(tester, 3);
      expect(tester.widget<DataTableView<MaintenanceRow>>(table).rows.map((r) => r.code).toList(),
          ['REP-0002', 'SVC-0002']);
      await tester.tap(find.byKey(const ValueKey('dtv-filter-ALL')));
      await settle(tester, 3);

      // Type chip.
      await tester.tap(find.byKey(const ValueKey('approval-table-type-SERVICE')));
      await settle(tester, 3);
      expect(tester.widget<DataTableView<MaintenanceRow>>(table).rows.every((r) => !r.isRepair), isTrue);
      await tester.tap(find.byKey(const ValueKey('approval-table-type-ALL')));
      await settle(tester, 3);

      // Search.
      await tester.enterText(find.byType(TextField).first, 'WP-2222');
      await settle(tester, 3);
      expect(tester.widget<DataTableView<MaintenanceRow>>(table).rows.single.code, 'REP-0002');
      await tester.enterText(find.byType(TextField).first, '');
      await settle(tester, 3);

      // Sort by Amount (header tap) -> ascending.
      final amountHeader = find.text('AMOUNT');
      await tester.ensureVisible(amountHeader);
      await tester.pumpAndSettle();
      await tester.tap(amountHeader);
      await settle(tester, 3);
      final codesByAmount = tester
          .widget<DataTableView<MaintenanceRow>>(table)
          .controller!
          .sortedRows
          .map((r) => r.code)
          .toList();
      expect(codesByAmount, ['REP-0002', 'SVC-0002', 'REP-0001', 'SVC-0001']);

      // Export menu offers PDF, PNG and Detailed PDF.
      await tester.tap(find.byKey(const ValueKey('dtv-export')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dtv-export-pdf')), findsOneWidget);
      expect(find.byKey(const ValueKey('dtv-export-png')), findsOneWidget);
      expect(find.byKey(const ValueKey('dtv-export-pdf-detailed')), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Service approval detail: every section, approve buttons ($label)', (tester) async {
      surface(tester, size);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: ServiceApprovalDetailScreen(
          recordId: 's1',
          firestoreOverride: db,
          currentUidOverride: 'uidAdmin',
        ),
      ));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Done by: Mechanic Mike'), findsOneWidget);
      expect(find.text('Items done (2)'), findsOneWidget);
      expect(find.text('✓ ENGINE OIL CHANGE'), findsOneWidget);
      expect(find.text('Note: SHELL 15W40'), findsOneWidget);
      expect(find.text('Items NOT done (1)'), findsOneWidget);
      expect(find.text('Reason: OUT OF STOCK'), findsOneWidget);
      expect(find.text('Optional items (2)'), findsOneWidget);
      expect(find.textContaining('+ WIPER BLADES'), findsOneWidget);
      expect(find.text('+ COOLANT TOP UP'), findsOneWidget);
      expect(find.textContaining('the service form has no test / check fields'), findsOneWidget);
      expect(find.text('BRAKES SOUND OK'), findsOneWidget);
      expect(find.text('Photos (0)'), findsOneWidget);
      expect(find.byKey(const ValueKey('service-detail-total')), findsOneWidget);
      expect(find.widgetWithText(ElevatedButton, 'APPROVE'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'RETURN'), findsOneWidget);
    });

    testWidgets('Service detail without optional items shows "None" ($label)', (tester) async {
      surface(tester, size);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: ServiceApprovalDetailScreen(
          recordId: 's2',
          firestoreOverride: db,
          currentUidOverride: 'uidAdmin',
        ),
      ));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Optional items (0)'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('service-detail-section-optional')),
          matching: find.text('None'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('service-detail-section-notes')),
          matching: find.text('None'),
        ),
        findsOneWidget,
      );
      expect(find.text('✓ GREASE'), findsOneWidget);
    });

    testWidgets('Repair History REPAIRS + SERVICES: mixed, newest first ($label)', (tester) async {
      surface(tester, size);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: RepairHistoryScreen(
          prefillVehicleNumber: 'WP-1234',
          firestoreOverride: db,
          currentUidOverride: 'uidAdmin',
        ),
      ));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('history-view-mixed')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      final view = tester.widget<DataTableView<MaintenanceRow>>(find.byType(DataTableView<MaintenanceRow>));
      expect(view.columns.map((c) => c.label).toList(), [
        'Date', 'Type', 'Code', 'Description / Summary', 'Status', 'Km',
        'Garage / Done by', 'Amount', 'Approved by', 'Approved date',
      ]);
      expect(view.rows.map((r) => r.code).toList(), ['REP-0001', 'SVC-0001', 'SVC-0002']);
      expect(view.rows.map((r) => r.type).toSet(), {MaintenanceType.repair, MaintenanceType.service});

      await tester.tap(find.byKey(const ValueKey('history-type-REPAIR')));
      await settle(tester, 3);
      expect(
        tester.widget<DataTableView<MaintenanceRow>>(find.byType(DataTableView<MaintenanceRow>)).rows.single.code,
        'REP-0001',
      );
      // Back to the original repairs-only table.
      await tester.tap(find.byKey(const ValueKey('history-view-repairs')));
      await settle(tester);
      expect(find.byType(DataTableView<MaintenanceRow>), findsNothing);
      expect(find.byType(RepairsTable), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
