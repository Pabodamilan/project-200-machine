// Old Fuel Entry + optional voucher (Fuel Vouchers): the old form / save /
// Google Sheet row are unchanged without FUEL_ENTER or active vouchers;
// with a voucher the fuel_entries doc is saved first, then a linked
// fuel_fills doc (best effort, ids on both docs); a failed voucher write
// flags the entry (orange message) and admin / owner can retry it from
// Fuel Reports (Voucher column, chip, edit warning).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/fuel_logic.dart';
import 'package:project_200_machine/fuel_screens.dart';
import 'package:project_200_machine/main.dart'
    show AppTheme, FuelEntryScreen, GoogleSheetsService, ManagementFuelReportsScreen, fuelEntryVoucherText;

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
final _now = DateTime(2026, 11, 20, 10);
final _vBig = voucherDocId('CPC-001');
final _vSmall = voucherDocId('CPC-002');

const _oldEntryKeys = {
  'supervisorUid', 'supervisorName', 'fuelStationId', 'fuelStationName', 'truckNumber',
  'liters', 'amount', 'billNumber', 'billPhotoBase64', 'createdAt', 'date',
};

Future<FakeFirebaseFirestore> _fixture({bool vouchers = true}) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
  await db.collection('users').doc('uidOld').set({'name': 'Old Ollie', 'role': 'supervisor', 'canAccessFuel': true});
  await db.collection('users').doc('uidSup').set({
    'name': 'Sup Sam',
    'role': 'supervisor',
    'canAccessFuel': true,
    'fuelPermissions': [kPermFuelView, kPermFuelEnter],
  });
  await db.collection('users').doc('uidMgmt').set({'name': 'Mia', 'role': 'management', 'canEditReports': true});
  await db.collection('fuel_stations').doc('st1').set({'name': 'CPC'});
  await db.collection('trucks').doc('t1').set({'truckNumber': 'WP-1111', 'gpsDeviceId': '9', 'isCompanyTruck': true});
  if (vouchers) {
    final repo = FuelRepo(db);
    await repo.createVoucher(
        voucherNo: 'CPC-001', station: 'Kandy', totalAmount: 50000, issuedDate: DateTime.utc(2026, 11, 1), uid: 'uidAdmin', name: 'Admin');
    await repo.createVoucher(
        voucherNo: 'CPC-002', station: 'Gampola', totalAmount: 1000, issuedDate: DateTime.utc(2026, 11, 2), uid: 'uidAdmin', name: 'Admin');
  }
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  late List<(String, List<dynamic>, String?)> sheetRows;
  setUp(() {
    sheetRows = [];
    GoogleSheetsService.sendRowOverride = (sheet, row, id) async => sheetRows.add((sheet, row, id));
  });
  tearDown(() => GoogleSheetsService.sendRowOverride = null);

  Future<void> settle(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  void surface(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  double km = 15000;
  Future<void> pumpEntry(WidgetTester tester, FirebaseFirestore db, String uid, {Size size = const Size(390, 900)}) async {
    surface(tester, size);
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      theme: AppTheme.light(),
      home: FuelEntryScreen(
        supervisorName: 'Sup Sam',
        firestoreOverride: db,
        currentUidOverride: uid,
        gpsKmOverride: (_) async => GpsKmReading(km, _now.subtract(const Duration(minutes: 1))),
        nowOverride: () => _now,
        billPhotoOverride: _png,
      ),
    ));
    await settle(tester);
  }

  Future<void> tapVisible(WidgetTester tester, Finder f) async {
    await tester.ensureVisible(f);
    await tester.tap(f);
    await settle(tester, 4);
  }

  Future<void> fillOldFields(WidgetTester tester, {String truck = 'WP-1111', String litres = '40', String amount = '12000'}) async {
    await tapVisible(tester, find.byType(DropdownButtonFormField<String>).first);
    await tester.tap(find.text('CPC').last);
    await settle(tester, 3);
    final truckField = find.widgetWithText(TextField, 'Truck Number');
    if (truck.isNotEmpty && truckField.evaluate().isNotEmpty) await tester.enterText(truckField, truck);
    await tester.enterText(find.widgetWithText(TextField, 'Fuel (Liters)'), litres);
    await tester.enterText(find.widgetWithText(TextField, 'Amount (Rs.)'), amount);
    await tester.pump();
  }

  Future<void> submit(WidgetTester tester) => tapVisible(tester, find.text('SUBMIT FUEL ENTRY'));

  testWidgets('no FUEL_ENTER: old form, old save + Sheet row exactly as before', (tester) async {
    final db = await _fixture();
    await pumpEntry(tester, db, 'uidOld');
    expect(find.byKey(const ValueKey('fuel-entry-voucher-section')), findsNothing);
    await fillOldFields(tester);
    await submit(tester);
    await settle(tester, 4);
    final entries = (await db.collection('fuel_entries').get()).docs;
    expect(entries.single.data().keys.toSet(), _oldEntryKeys);
    expect(entries.single['truckNumber'], 'WP-1111');
    expect(entries.single['supervisorUid'], 'uidOld');
    expect((await db.collection('fuel_fills').get()).docs, isEmpty);
    expect(sheetRows.single.$1, 'Fuel_Reports');
    expect(sheetRows.single.$2.length, 8);
    expect(sheetRows.single.$2.sublist(1, 7), ['Sup Sam', 'CPC', 'WP-1111', '40', '12000', '']);
    expect(sheetRows.single.$3, entries.single.id);
  });

  testWidgets('long station name: no overflow at 390 px, ellipsized', (tester) async {
    final db = await _fixture();
    await db.collection('fuel_stations').doc('st2').set({'name': 'Ceypetco Kandy Filling Station Peradeniya Road'});
    await pumpEntry(tester, db, 'uidOld');
    await tapVisible(tester, find.byType(DropdownButtonFormField<String>).first);
    await tester.tap(find.text('Ceypetco Kandy Filling Station Peradeniya Road').last);
    await settle(tester, 3);
    expect(tester.takeException(), isNull);
    final selected = tester.widget<Text>(find.text('Ceypetco Kandy Filling Station Peradeniya Road').first);
    expect(selected.overflow, TextOverflow.ellipsis);
    expect(selected.maxLines, 1);
  });

  testWidgets('FUEL_ENTER but no active vouchers: old form', (tester) async {
    final db = await _fixture(vouchers: false);
    await pumpEntry(tester, db, 'uidSup');
    expect(find.byKey(const ValueKey('fuel-entry-voucher-section')), findsNothing);
    expect(find.widgetWithText(TextField, 'Truck Number'), findsOneWidget);
  });

  for (final size in [const Size(390, 900), const Size(1200, 1000)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('voucher chosen: truck picker required, entry saved, linked fill created ($label)', (tester) async {
      final db = await _fixture();
      km = 15000;
      await pumpEntry(tester, db, 'uidSup', size: size);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('fuel-entry-voucher-section')), findsOneWidget);
      // Two active vouchers: nothing pre-selected ("No voucher").
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('fuel-entry-voucher-none'))).selected, isTrue);
      expect(find.byKey(ValueKey('fuel-entry-voucher-low-$_vSmall')), findsNothing);
      expect(find.widgetWithText(TextField, 'Truck Number'), findsOneWidget);

      await fillOldFields(tester, truck: '');
      await tapVisible(tester, find.byKey(ValueKey('fuel-entry-voucher-$_vBig')));
      expect(find.widgetWithText(TextField, 'Truck Number'), findsNothing);
      expect(find.byKey(const ValueKey('fuel-entry-truck-pick')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-entry-balance'))).data,
          'Balance Rs 50,000.00 · Balance after: Rs 38,000.00');

      await submit(tester);
      expect(find.text('Pick the truck from the list for the voucher record.'), findsOneWidget);
      expect((await db.collection('fuel_entries').get()).docs, isEmpty);

      await tapVisible(tester, find.byKey(const ValueKey('fuel-entry-truck-pick')));
      await tester.tap(find.byKey(const ValueKey('fuel-truck-WP-1111')));
      await settle(tester, 4);
      expect(find.byKey(const ValueKey('fuel-entry-last-fill')), findsOneWidget);
      expect(find.byKey(const ValueKey('fuel-entry-gps')), findsOneWidget);
      await tapVisible(tester, find.byKey(const ValueKey('fuel-entry-note-toggle')));
      await tester.enterText(find.byKey(const ValueKey('fuel-entry-fill-note')), 'Full at Kandy');
      expect(tester.takeException(), isNull);
      await submit(tester);
      await settle(tester, 8);

      final entry = (await db.collection('fuel_entries').get()).docs.single;
      final fill = (await db.collection('fuel_fills').get()).docs.single;
      // Old fields exactly as before + only the three link fields.
      expect(entry.data().keys.toSet(), {..._oldEntryKeys, 'fuelFillId', 'fuelVoucherId', 'fuelVoucherNo'});
      expect(entry['truckNumber'], 'WP-1111');
      expect(entry['fuelFillId'], fill.id);
      expect(entry['fuelVoucherNo'], 'CPC-001');
      expect(fill['fuelEntryId'], entry.id);
      expect(fill['voucherId'], _vBig);
      expect(fill['vehicleId'], 't1');
      expect(fill['litres'], 40);
      expect(fill['amount'], 12000);
      expect(fill['kmAtFill'], 15000);
      expect(fill['kmSource'], 'gps');
      expect(fill['fullTank'], isTrue);
      expect(fill['note'], 'Full at Kandy');
      expect(fill['enteredByUid'], 'uidSup');
      expect(sheetRows.single.$2.sublist(1, 7), ['Sup Sam', 'CPC', 'WP-1111', '40', '12000', '']);
      expect(find.byKey(const ValueKey('fuel-entry-fill-failed')), findsNothing);
    });
  }

  testWidgets('amount > balance blocks that voucher; "No voucher" still saves', (tester) async {
    final db = await _fixture();
    await pumpEntry(tester, db, 'uidSup');
    await fillOldFields(tester, amount: '5000');
    await tapVisible(tester, find.byKey(ValueKey('fuel-entry-voucher-$_vSmall')));
    expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-entry-voucher-error'))).data,
        contains('Rs 1,000.00 left'));
    expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('fuel-entry-voucher-none'))).selected, isTrue);
    await submit(tester);
    await settle(tester, 4);
    expect((await db.collection('fuel_entries').get()).docs.single.data().keys.toSet(), _oldEntryKeys);
    expect((await db.collection('fuel_fills').get()).docs, isEmpty);
  });

  testWidgets('voucher write fails: entry still saved + flagged; admin retries from Fuel Reports once', (tester) async {
    final db = await _fixture();
    await pumpEntry(tester, db, 'uidSup');
    await fillOldFields(tester, truck: '');
    await tapVisible(tester, find.byKey(ValueKey('fuel-entry-voucher-$_vBig')));
    await tapVisible(tester, find.byKey(const ValueKey('fuel-entry-truck-pick')));
    await tester.tap(find.byKey(const ValueKey('fuel-truck-WP-1111')));
    await settle(tester, 4);
    // Voucher closed by someone else before submit -> the fill write fails.
    await db.collection('fuel_vouchers').doc(_vBig).update({'status': 'closed'});
    await submit(tester);
    await settle(tester, 8);
    expect(find.byKey(const ValueKey('fuel-entry-fill-failed')), findsOneWidget);
    expect(find.text('Entry saved, voucher record failed - tell admin'), findsOneWidget);
    var entry = (await db.collection('fuel_entries').get()).docs.single;
    expect(entry['fuelFillSyncError'], 'This voucher is not active.');
    expect(entry['fuelVoucherNo'], 'CPC-001');
    expect((await db.collection('fuel_fills').get()).docs, isEmpty);
    expect(sheetRows.length, 1); // Sheet row still sent
    expect(fuelEntryVoucherText(entry.data()), 'Not recorded');

    // Management (can edit reports, not admin): chip, no retry.
    await db.collection('fuel_vouchers').doc(_vBig).update({'status': 'active'});
    surface(tester, const Size(1400, 1000));
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      home: ManagementFuelReportsScreen(firestoreOverride: db, currentUidOverride: 'uidMgmt'),
    ));
    await settle(tester, 10);
    expect(find.text('Voucher'), findsWidgets); // column header
    expect(find.byKey(ValueKey('fuel-report-not-recorded-${entry.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('fuel-report-retry-${entry.id}')), findsNothing);

    // Admin: retry (twice) -> one fill, linked, flag cleared.
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      home: ManagementFuelReportsScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin'),
    ));
    await settle(tester, 10);
    final retry = find.byKey(ValueKey('fuel-report-retry-${entry.id}'));
    await tapVisible(tester, retry);
    await settle(tester, 6);
    final fills = (await db.collection('fuel_fills').get()).docs;
    expect(fills.length, 1);
    final e = (await db.collection('fuel_entries').doc(fills.single['fuelEntryId']).get()).data()!;
    expect(e.containsKey('fuelFillSyncError'), isFalse);
    expect(e.containsKey('fuelFillPending'), isFalse);
    expect(e['fuelFillId'], fills.single.id);
    expect(fills.single['enteredByUid'], 'uidAdmin');
    expect(fills.single['enteredByName'], 'Sup Sam (retried by Admin)');
    // Same client id: a second retry saves nothing new.
    await retryLinkedFuelFill(
      db: db,
      entryRef: db.collection('fuel_entries').doc(fills.single['fuelEntryId']),
      entry: {...e, 'fuelFillPending': {'voucherId': _vBig, 'vehicleId': 't1', 'litres': 40, 'amount': 12000}},
      uid: 'uidAdmin',
      name: 'Admin',
    );
    expect((await db.collection('fuel_fills').get()).docs.length, 1);
    expect(find.byKey(ValueKey('fuel-report-not-recorded-${fills.single['fuelEntryId']}')), findsNothing);
  });

  testWidgets('Fuel Reports: Voucher column text + linked-entry edit warning', (tester) async {
    final db = await _fixture();
    await db.collection('fuel_entries').doc('e1').set({
      'supervisorUid': 'uidSup', 'supervisorName': 'Sup Sam', 'fuelStationName': 'CPC',
      'truckNumber': 'WP-1111', 'liters': 40, 'amount': 12000, 'date': '2026-11-20',
      'createdAt': Timestamp.now(), 'fuelVoucherNo': 'CPC-001', 'fuelFillId': 'f1', 'fuelVoucherId': _vBig,
    });
    await db.collection('fuel_entries').doc('e2').set({
      'supervisorUid': 'uidSup', 'supervisorName': 'Sup Sam', 'fuelStationName': 'CPC',
      'truckNumber': 'WP-1111', 'liters': 10, 'amount': 3000, 'date': '2026-11-19', 'createdAt': Timestamp.now(),
    });
    expect(fuelEntryVoucherText({'fuelVoucherNo': 'CPC-001'}), 'CPC-001');
    expect(fuelEntryVoucherText({}), '');
    surface(tester, const Size(1400, 1000));
    await tester.pumpWidget(MaterialApp(
      home: ManagementFuelReportsScreen(firestoreOverride: db, currentUidOverride: 'uidAdmin'),
    ));
    await settle(tester, 10);
    expect(tester.takeException(), isNull);
    expect(find.text('CPC-001'), findsOneWidget);
    // Edit the linked entry: warning shown.
    final edits = find.byIcon(Icons.edit);
    await tapVisible(tester, edits.last); // newest-last order: e1 (11-20) is last
    expect(find.byKey(const ValueKey('fuel-entry-linked-warning')), findsOneWidget);
  });

  testWidgets('two linked full-tank entries -> km/L in Fuel Vouchers data', (tester) async {
    final db = await _fixture();
    for (final (k, litres, amount) in [(15000.0, '40', '12000'), (15400.0, '40', '12000')]) {
      km = k;
      await pumpEntry(tester, db, 'uidSup');
      await fillOldFields(tester, truck: '', litres: litres, amount: amount);
      await tapVisible(tester, find.byKey(ValueKey('fuel-entry-voucher-$_vBig')));
      await tapVisible(tester, find.byKey(const ValueKey('fuel-entry-truck-pick')));
      await tester.tap(find.byKey(const ValueKey('fuel-truck-WP-1111')));
      await settle(tester, 4);
      await submit(tester);
      await settle(tester, 8);
    }
    final fills = await FuelRepo(db).fillsForTruck('t1');
    expect(fills.length, 2);
    final iv = fuelIntervals(fills).single;
    expect(iv.km, 400);
    expect(iv.kmPerL, 10);
  });
}
