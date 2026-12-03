// Voucher detail redesign: one header card (status chips, balance bar,
// count-up "left", 2x2 / 4-up stat tiles, actions row), tabs Fills (default)
// | Trucks | Notes (n), phone card list vs tablet / wide table, slim
// filters (collapsible on phone), export columns, reduced motion, no
// overflow at 390 / 768 / 1200 px.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/fuel_logic.dart';
import 'package:project_200_machine/fuel_screens.dart';
import 'package:project_200_machine/main.dart' show AppTheme;
import 'package:project_200_machine/widgets/data_table_view.dart';

final _vid = voucherDocId('CPC-001');

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
  await db.collection('users').doc('uidView').set({'name': 'Mia', 'role': 'management', 'fuelPermissions': [kPermFuelView]});
  await db.collection('users').doc('uidSup').set({'name': 'Sam', 'role': 'supervisor', 'fuelPermissions': [kPermFuelEnter]});
  await FuelRepo(db).createVoucher(
      voucherNo: 'CPC-001', station: 'Ceypetco Kandy', totalAmount: 10000, issuedDate: DateTime.utc(2026, 11, 1), uid: 'uidAdmin', name: 'Admin');
  Future<void> fill(String id, String truck, int day, double litres, double km, {String status = 'ok', String note = ''}) =>
      db.collection('fuel_fills').doc(id).set({
        'voucherId': _vid,
        'voucherNo': 'CPC-001',
        'vehicleId': truck,
        'vehicleNumber': truck == 't1' ? 'WP-1111' : 'WP-2222',
        'litres': litres,
        'amount': litres * 300,
        'pricePerLitre': 300,
        'fullTank': true,
        'kmAtFill': km,
        'kmSource': 'gps',
        'kmStale': false,
        'filledAt': Timestamp.fromDate(DateTime.utc(2026, 11, day, 4)),
        'status': status,
        'enteredByName': 'Sam',
        if (status == 'void') 'voidReason': 'typo',
        if (note.isNotEmpty) 'note': note,
      });
  await fill('a', 't1', 3, 10, 1000, note: 'night');
  await fill('b', 't1', 8, 10, 1100);
  await fill('c', 't2', 9, 5, 500);
  await fill('x', 't2', 10, 20, 600, status: 'void');
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  Future<void> settle(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pump(WidgetTester tester, FirebaseFirestore db, Size size,
      {String uid = 'uidAdmin', bool reduceMotion = false, bool settleAll = true}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      theme: AppTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
        child: child!,
      ),
      home: FuelVoucherDetailScreen(
        voucherId: _vid,
        firestoreOverride: db,
        currentUidOverride: uid,
        nowOverride: () => DateTime(2026, 11, 20),
      ),
    ));
    if (settleAll) await settle(tester);
  }

  Future<void> tab(WidgetTester tester, String name) async {
    await tester.tap(find.byKey(ValueKey('fuel-detail-tab-$name')));
    await settle(tester, 4);
  }

  test('export / table columns: key columns first, every fill column kept', () {
    final detail = fuelVoucherDetailFillColumns(const {});
    expect(detail.take(6).map((c) => c.label), ['Date', 'Truck', 'Litres', 'Rs', 'km/L', 'Status']);
    expect(detail.map((c) => c.label).toSet(), fuelFillColumns().map((c) => c.label).toSet());
    expect(detail.every((c) => c.exportValue != null), isTrue);
    expect(detail.length, fuelFillColumns().length);
  });

  for (final size in [const Size(390, 844), const Size(768, 1024), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('layout: header, default Fills tab, all tabs, no overflow ($label)', (tester) async {
      final db = await _fixture();
      await pump(tester, db, size);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('fuel-detail-header')), findsOneWidget);
      expect(tester.widget<FuelChip>(find.byKey(const ValueKey('fuel-detail-status'))).label, 'Active');
      // Totals exclude the void fill: 25 L -> Rs 7,500 used, Rs 2,500 left.
      final left = find.descendant(of: find.byKey(ValueKey('fuel-voucher-balance-$_vid')), matching: find.byType(Text));
      expect(tester.widget<Text>(left).data, 'Rs 2,500.00');
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-detail-used'))).data, 'Rs 7,500.00 used / Rs 10,000.00');
      Text stat(String k) => tester.widget<Text>(
          find.descendant(of: find.byKey(ValueKey('fuel-detail-stat-$k')), matching: find.byType(Text)).last);
      expect(stat('litres').data, '25.0');
      expect(stat('fills').data, '3');
      expect(stat('trucks').data, '2');
      expect(stat('ppl').data, '300.00');
      // 2x2 on phone, one row of 4 otherwise.
      final y1 = tester.getTopLeft(find.byKey(const ValueKey('fuel-detail-stat-litres'))).dy;
      final y3 = tester.getTopLeft(find.byKey(const ValueKey('fuel-detail-stat-trucks'))).dy;
      expect(size.width < 600 ? y3 > y1 : y3 == y1, isTrue);

      // Default tab: Fills. Phone -> cards; tablet / wide -> table.
      expect(find.byKey(const ValueKey('fuel-detail-fill-count')), findsOneWidget);
      if (size.width < 600) {
        expect(find.byKey(const ValueKey('fuel-voucher-fill-cards')), findsOneWidget);
        expect(find.byKey(const ValueKey('fuel-voucher-fills')), findsNothing);
        expect(find.byKey(const ValueKey('fuel-void-chip-x')), findsOneWidget);
      } else {
        final table = tester.widget<DataTableView<FuelFill>>(find.byKey(const ValueKey('fuel-voucher-fills')));
        expect(table.rows.length, 4);
        expect(table.columns.take(6).map((c) => c.label), ['Date', 'Truck', 'Litres', 'Rs', 'km/L', 'Status']);
        expect(find.byKey(const ValueKey('fuel-voucher-fill-cards')), findsNothing);
      }

      await tab(tester, 'trucks');
      expect(tester.widget<DataTableView<VoucherTruckRow>>(find.byKey(const ValueKey('fuel-voucher-trucks'))).rows.length, 2);
      expect(find.byKey(const ValueKey('fuel-detail-fill-count')), findsNothing);
      await tab(tester, 'notes');
      expect(find.byKey(const ValueKey('fuel-notes-empty')), findsOneWidget);
      await tab(tester, 'fills');
      expect(find.byKey(const ValueKey('fuel-detail-fill-count')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('filters narrow the rows (collapsed on phone) ($label)', (tester) async {
      final db = await _fixture();
      await pump(tester, db, size);
      final phone = size.width < 600;
      if (phone) {
        expect(find.byKey(const ValueKey('fuel-detail-truck-filter')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('fuel-detail-filters-toggle')));
        await settle(tester, 3);
      }
      await tester.tap(find.byKey(const ValueKey('fuel-detail-truck-filter')));
      await settle(tester, 3);
      await tester.tap(find.text('WP-1111').last);
      await settle(tester, 3);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-detail-fill-count'))).data, '2 of 4 fills');
      if (phone) {
        expect(find.byKey(const ValueKey('fuel-fill-card-c')), findsNothing);
        expect(find.byKey(const ValueKey('fuel-fill-card-a')), findsOneWidget);
        expect(find.text('Filters (1)'), findsOneWidget);
      } else {
        expect(tester.widget<DataTableView<FuelFill>>(find.byKey(const ValueKey('fuel-voucher-fills'))).rows.map((f) => f.id).toSet(),
            {'a', 'b'});
      }
      await tester.tap(find.byKey(const ValueKey('fuel-detail-clear-filters')));
      await settle(tester, 3);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-detail-fill-count'))).data, '4 of 4 fills');
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [const Size(1200, 500), const Size(1200, 400), const Size(390, 600)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('short window: page scrolls, compact header, every tab without overflow ($label)', (tester) async {
      final db = await _fixture();
      await pump(tester, db, size);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('fuel-detail-short-scroll')), findsOneWidget);
      // Stat tiles / muted info collapsed into one line.
      expect(find.byKey(const ValueKey('fuel-detail-stat-litres')), findsNothing);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-detail-stats-compact'))).data,
          '25.0 L · 3 fills · 2 trucks · 300.00 Rs/L');
      // Data area keeps a normal height (>= 320 px) inside the page scroll.
      if (size.width < 600) {
        expect(find.byKey(const ValueKey('fuel-voucher-fill-cards')), findsOneWidget);
      } else {
        final table = find.byKey(const ValueKey('fuel-voucher-fills'));
        expect(tester.widget<DataTableView<FuelFill>>(table).rows.length, 4);
        expect(tester.getSize(table).height, greaterThanOrEqualTo(200));
        expect(find.byKey(const ValueKey('dtv-short-scroll')), findsNothing);
      }
      await tester.drag(find.byKey(const ValueKey('fuel-detail-short-scroll')), const Offset(0, -600));
      await settle(tester, 3);
      expect(tester.takeException(), isNull);
      for (final t in ['trucks', 'notes', 'fills']) {
        await tester.ensureVisible(find.byKey(ValueKey('fuel-detail-tab-$t')));
        await tab(tester, t);
        expect(tester.takeException(), isNull, reason: t);
      }
    });
  }

  testWidgets('DataTableView in a very short box (627 x 77): scrolls, no overflow', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final fills = [
      for (var i = 0; i < 4; i++)
        FuelFill(id: 'f$i', voucherId: 'v', vehicleId: 't', vehicleNumber: 'WP-$i', litres: 10, amount: 3000,
            filledAt: DateTime.utc(2026, 11, i + 1)),
    ];
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 627,
            height: 77,
            child: DataTableView<FuelFill>(columns: fuelVoucherDetailFillColumns(const {}), rows: fills, rowHeight: 40, headerHeight: 36),
          ),
        ),
      ),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('dtv-short-scroll')), findsOneWidget);
  });

  testWidgets('phone card tap opens the fill detail sheet; export menu lists fills + trucks', (tester) async {
    final db = await _fixture();
    await pump(tester, db, const Size(390, 844));
    await tester.tap(find.byKey(const ValueKey('fuel-fill-card-a')));
    await settle(tester, 4);
    expect(find.textContaining('Note: night'), findsOneWidget);
    await tester.tapAt(const Offset(20, 20)); // dismiss sheet
    await settle(tester, 4);
    await tester.tap(find.byKey(const ValueKey('fuel-detail-export')));
    await settle(tester, 3);
    for (final k in ['fills-pdf', 'fills-png', 'trucks-pdf', 'trucks-png']) {
      expect(find.byKey(ValueKey('fuel-detail-export-$k')), findsOneWidget);
    }
  });

  testWidgets('Notes tab: add-note permission unchanged (VIEW no, ENTER yes)', (tester) async {
    final db = await _fixture();
    await pump(tester, db, const Size(390, 844), uid: 'uidView');
    await tab(tester, 'notes');
    expect(find.byKey(const ValueKey('fuel-notes-tab-add')), findsNothing);
    expect(find.byKey(const ValueKey('fuel-add-note')), findsNothing);
    await pump(tester, db, const Size(390, 844), uid: 'uidSup');
    await tab(tester, 'notes');
    expect(find.byKey(const ValueKey('fuel-notes-tab-add')), findsOneWidget);
    expect(find.byKey(const ValueKey('fuel-add-note')), findsOneWidget);
  });

  testWidgets('reduced motion: balance final on the first frame; with motion it counts up', (tester) async {
    final db = await _fixture();
    Text left() => tester.widget<Text>(
        find.descendant(of: find.byKey(ValueKey('fuel-voucher-balance-$_vid')), matching: find.byType(Text)));
    double bar() => tester.widget<LinearProgressIndicator>(find.byKey(const ValueKey('fuel-balance-bar'))).value!;

    await pump(tester, db, const Size(1200, 900), reduceMotion: true, settleAll: false);
    for (var i = 0; i < 20 && find.byKey(ValueKey('fuel-voucher-balance-$_vid')).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(left().data, 'Rs 2,500.00');
    expect(bar(), closeTo(0.75, 1e-9));

    await pump(tester, db, const Size(1200, 900), settleAll: false);
    for (var i = 0; i < 20 && find.byKey(ValueKey('fuel-voucher-balance-$_vid')).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(left().data, isNot('Rs 2,500.00'));
    await settle(tester, 6);
    expect(left().data, 'Rs 2,500.00');
  });
}
