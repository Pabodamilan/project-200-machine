// Fuel follow-up: Record-fill voucher picker (Low chip, Balance after,
// Save disabled until chosen, fill note), voucher-wise fills on voucher
// detail (Void chip, totals exclude void, truck / date filters, export
// columns), Fills-tab voucher filter, leftover balance notes (validation,
// append-only, permissions), close prompt and "Balance note missing".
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

final _now = DateTime(2026, 11, 20, 10);
final _v1 = voucherDocId('CPC-001');
final _v2 = voucherDocId('CPC-002');

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  Future<void> user(String id, String name, String role, [List<String>? perms]) =>
      db.collection('users').doc(id).set({'name': name, 'role': role, 'fuelPermissions': ?perms});
  await user('uidAdmin', 'Admin', 'admin');
  await user('uidSup', 'Sup Sam', 'supervisor', [kPermFuelView, kPermFuelEnter]);
  await user('uidView', 'Mia', 'management', [kPermFuelView]);
  await user('uidMan', 'Max', 'management', [kPermFuelManage]);
  await db.collection('trucks').doc('t1').set({'truckNumber': 'WP-1111', 'gpsDeviceId': '9', 'isCompanyTruck': true});
  await db.collection('trucks').doc('t2').set({'truckNumber': 'WP-2222', 'isCompanyTruck': true});
  final repo = FuelRepo(db);
  await repo.createVoucher(
      voucherNo: 'CPC-001', station: 'Kandy', totalAmount: 10000, issuedDate: DateTime.utc(2026, 11, 1), uid: 'uidAdmin', name: 'Admin');
  await repo.createVoucher(
      voucherNo: 'CPC-002', station: 'Gampola', totalAmount: 1000, issuedDate: DateTime.utc(2026, 11, 2), uid: 'uidAdmin', name: 'Admin');
  return db;
}

Future<void> _fill(FirebaseFirestore db, String id, String voucher, String truck, int day, double litres, double km,
        {String status = 'ok', String reason = '', String note = ''}) =>
    db.collection('fuel_fills').doc(id).set({
      'voucherId': voucher,
      'voucherNo': voucher == _v1 ? 'CPC-001' : 'CPC-002',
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
      'enteredByName': 'Sup Sam',
      if (reason.isNotEmpty) 'voidReason': reason,
      if (note.isNotEmpty) 'note': note,
    });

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

  void surface(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  group('logic', () {
    test('balance note validation', () {
      expect(validateBalanceNote(text: 'ok', balance: 500), contains('at least 3'));
      expect(validateBalanceNote(text: 'Cash back', amount: 600, balance: 500), contains('Rs 500.00'));
      expect(validateBalanceNote(text: 'Cash back', amount: 0, balance: 500), isNotNull);
      expect(validateBalanceNote(text: 'Cash back', amount: 500, balance: 500), isNull);
      expect(validateBalanceNote(text: 'Cash back', balance: 500), isNull);
    });

    test('balance note missing: closed + money left + no note', () {
      const closed = FuelVoucher(id: 'v', voucherNo: 'A', station: 'S', totalAmount: 1000, status: 'closed');
      const active = FuelVoucher(id: 'v', voucherNo: 'A', station: 'S', totalAmount: 1000);
      final left = summarizeVoucher(closed, const []);
      expect(balanceNoteMissing(closed, left, 0), isTrue);
      expect(balanceNoteMissing(closed, left, 1), isFalse);
      expect(balanceNoteMissing(active, left, 0), isFalse);
    });

    test('export columns include every fill field', () {
      final labels = [for (final c in fuelFillColumns()) if (c.exportValue != null) c.label];
      expect(labels, [
        'Date', 'Truck', 'Voucher', 'Litres', 'Rs', 'Rs/L', 'Full', 'Km', 'km/L', 'Km src',
        'Entered by', 'Note', 'Status', 'Void reason',
      ]);
      expect(fuelVoucherFillExportFilters(truck: 'WP-1111', dates: '2026-11-01 – 2026-11-30'),
          ['Truck: WP-1111', 'Dates: 2026-11-01 – 2026-11-30']);
    });

    test('repo: note append-only + idempotent; amount > balance refused', () async {
      final db = await _fixture();
      final repo = FuelRepo(db);
      final v = (await repo.voucher(_v2))!;
      await expectLater(
        repo.addVoucherNote(noteId: 'n0', voucher: v, text: 'too much', amount: 5000, uid: 'u', name: 'n'),
        throwsA(isA<StateError>()),
      );
      expect(await repo.addVoucherNote(noteId: 'n1', voucher: v, text: 'Cash returned', amount: 400, category: 'Cash returned', uid: 'uidSup', name: 'Sup Sam'), isTrue);
      expect(await repo.addVoucherNote(noteId: 'n1', voucher: v, text: 'Cash returned', uid: 'uidSup', name: 'Sup Sam'), isFalse);
      final d = (await db.collection('fuel_voucher_notes').doc('n1').get()).data()!;
      expect(d['voucherId'], _v2);
      expect(d['voucherNo'], 'CPC-002');
      expect(d['amount'], 400);
      expect(d['category'], 'Cash returned');
      expect(d['balanceAtNote'], 1000);
      expect(d['createdByUid'], 'uidSup');
      expect((await db.collection('fuel_voucher_notes').get()).docs.length, 1);
    });
  });

  Future<void> pumpRecord(WidgetTester tester, FirebaseFirestore db, {Size size = const Size(390, 844)}) async {
    surface(tester, size);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: ElevatedButton(
              key: const ValueKey('open'),
              onPressed: () => Navigator.of(ctx).push(MaterialPageRoute(
                builder: (_) => RecordFuelFillScreen(
                  firestoreOverride: db,
                  currentUidOverride: 'uidSup',
                  gpsKmOverride: (_) async => GpsKmReading(15000, _now.subtract(const Duration(minutes: 1))),
                  nowOverride: () => _now,
                ),
              )),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('open')));
    await settle(tester);
  }

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('picker: 2 vouchers, no default, Low chip, Save disabled until chosen, balance after, note ($label)',
        (tester) async {
      final db = await _fixture();
      await _fill(db, 'x', _v2, 't2', 3, 3.1, 1000); // Rs 930 of 1,000 used -> 7% left -> Low
      await pumpRecord(tester, db, size: size);
      expect(tester.takeException(), isNull);
      expect(find.byKey(ValueKey('fuel-fill-voucher-$_v1')), findsOneWidget);
      expect(find.byKey(ValueKey('fuel-fill-voucher-$_v2')), findsOneWidget);
      expect(find.byKey(ValueKey('fuel-fill-voucher-low-$_v2')), findsOneWidget);
      expect(find.byKey(ValueKey('fuel-fill-voucher-low-$_v1')), findsNothing);
      expect(find.byKey(const ValueKey('fuel-fill-choose-voucher')), findsOneWidget);
      final save = find.byKey(const ValueKey('fuel-fill-save'));
      expect(tester.widget<ElevatedButton>(save).onPressed, isNull);

      await tester.tap(find.byKey(ValueKey('fuel-fill-voucher-$_v1')));
      await settle(tester, 2);
      expect(tester.widget<ElevatedButton>(save).onPressed, isNotNull);

      await tester.tap(find.byKey(const ValueKey('fuel-fill-truck')));
      await settle(tester, 4);
      await tester.tap(find.byKey(const ValueKey('fuel-truck-WP-1111')));
      await settle(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-litres')), '10');
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-amount')), '3000');
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-fill-balance'))).data,
          'Balance Rs 10,000.00 · Balance after: Rs 7,000.00');

      expect(find.byKey(const ValueKey('fuel-fill-note')), findsNothing); // collapsed
      final toggle = find.byKey(const ValueKey('fuel-fill-note-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await settle(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('fuel-fill-note')), 'Topped up at night');
      await tester.ensureVisible(save);
      await tester.tap(save);
      await settle(tester, 12);
      expect(tester.takeException(), isNull);
      final saved = (await db.collection('fuel_fills').where('voucherId', isEqualTo: _v1).get()).docs.single.data();
      expect(saved['note'], 'Topped up at night');
      expect(saved['amount'], 3000);
    });
  }

  testWidgets('single active voucher is pre-selected and can be changed', (tester) async {
    final db = await _fixture();
    await db.collection('fuel_vouchers').doc(_v2).update({'status': 'closed'});
    await pumpRecord(tester, db);
    final chip = tester.widget<ChoiceChip>(find.byKey(ValueKey('fuel-fill-voucher-$_v1')));
    expect(chip.selected, isTrue);
    expect(chip.onSelected, isNotNull);
    expect(tester.widget<ElevatedButton>(find.byKey(const ValueKey('fuel-fill-save'))).onPressed, isNotNull);
    expect(find.byKey(ValueKey('fuel-fill-voucher-$_v2')), findsNothing); // closed: not offered
  });

  Future<void> pumpDetail(WidgetTester tester, FirebaseFirestore db, String uid, String voucherId,
      {Size size = const Size(1200, 900)}) async {
    surface(tester, size);
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      theme: AppTheme.light(),
      home: FuelVoucherDetailScreen(
          voucherId: voucherId, firestoreOverride: db, currentUidOverride: uid, nowOverride: () => _now),
    ));
    await settle(tester, 10);
  }

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('voucher detail: all fills, Void chip + reason, totals exclude void, filters ($label)', (tester) async {
      final db = await _fixture();
      await _fill(db, 'a', _v1, 't1', 3, 10, 1000, note: 'night');
      await _fill(db, 'b', _v1, 't1', 8, 10, 1100);
      await _fill(db, 'c', _v1, 't2', 9, 5, 500);
      await _fill(db, 'x', _v1, 't2', 10, 20, 600, status: 'void', reason: 'typo');
      await pumpDetail(tester, db, 'uidView', _v1, size: size);
      expect(tester.takeException(), isNull);

      // Totals: 25 L x 300 = 7,500 used (void excluded) -> 2,500 left.
      final bal = find.descendant(of: find.byKey(ValueKey('fuel-voucher-balance-$_v1')), matching: find.byType(Text));
      expect(tester.widget<Text>(bal).data, 'Rs 2,500.00');
      final phone = size.width < 600;
      // Phone: card list; wide: table. Both list all 4 fills (void included).
      Set<String> shownIds() => phone
          ? {
              for (final id in ['a', 'b', 'c', 'x'])
                if (find.byKey(ValueKey('fuel-fill-card-$id')).evaluate().isNotEmpty) id,
            }
          : tester.widget<DataTableView<FuelFill>>(find.byKey(const ValueKey('fuel-voucher-fills'))).rows.map((f) => f.id).toSet();
      expect(shownIds(), {'a', 'b', 'c', 'x'});
      expect(find.byKey(const ValueKey('fuel-void-chip-x')), findsOneWidget);
      expect(find.textContaining('typo'), findsOneWidget);
      if (phone) {
        expect(find.byIcon(Icons.notes), findsOneWidget); // note icon on fill a
        expect(find.textContaining('10.00 km/L'), findsWidgets); // km/L of b: 100 km / 10 L
      } else {
        expect(find.text('night'), findsOneWidget);
        expect(find.text('10.00'), findsWidgets);
      }

      if (phone) {
        await tester.tap(find.byKey(const ValueKey('fuel-detail-filters-toggle')));
        await settle(tester, 3);
      }
      await tester.tap(find.byKey(const ValueKey('fuel-detail-truck-filter')));
      await settle(tester, 3);
      await tester.tap(find.text('WP-2222').last);
      await settle(tester, 3);
      expect(shownIds(), {'c', 'x'});
      // VIEW-only: can read, cannot add notes.
      expect(find.byKey(const ValueKey('fuel-add-note')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Fills tab: voucher filter', (tester) async {
    surface(tester, const Size(1200, 900));
    final db = await _fixture();
    await _fill(db, 'a', _v1, 't1', 3, 10, 1000);
    await _fill(db, 'b', _v2, 't2', 4, 2, 1000);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: FuelVouchersScreen(firestoreOverride: db, currentUidOverride: 'uidView', nowOverride: () => _now),
    ));
    await settle(tester, 10);
    await tester.tap(find.text('Fills'));
    await settle(tester, 6);
    final table = find.byKey(const ValueKey('fuel-fills-table'));
    expect(tester.widget<DataTableView<FuelFill>>(table).rows.length, 2);
    await tester.tap(find.byKey(const ValueKey('fuel-fills-voucher-filter')));
    await settle(tester, 3);
    await tester.tap(find.text('Voucher CPC-002').last);
    await settle(tester, 4);
    expect(tester.widget<DataTableView<FuelFill>>(table).rows.single.id, 'b');
  });

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('balance note: ENTER user adds one, read-only list, Notes chip ($label)', (tester) async {
      final db = await _fixture();
      await pumpDetail(tester, db, 'uidSup', _v2, size: size);
      expect(tester.widget<FuelChip>(find.byKey(const ValueKey('fuel-notes-chip'))).label, 'Notes (0)');
      final add = find.byKey(const ValueKey('fuel-add-note'));
      expect(add, findsOneWidget);
      await tester.ensureVisible(add);
      await tester.tap(add);
      await settle(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('fuel-note-text')), 'no');
      await tester.tap(find.byKey(const ValueKey('fuel-note-save')));
      await settle(tester, 3);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-note-error'))).data, contains('at least 3'));
      await tester.enterText(find.byKey(const ValueKey('fuel-note-text')), 'Driver returned the cash');
      await tester.enterText(find.byKey(const ValueKey('fuel-note-amount')), '2000');
      await tester.tap(find.byKey(const ValueKey('fuel-note-save')));
      await settle(tester, 3);
      expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-note-error'))).data, contains('Rs 1,000.00'));
      await tester.enterText(find.byKey(const ValueKey('fuel-note-amount')), '1000');
      await tester.tap(find.byKey(const ValueKey('fuel-note-cat-0')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('fuel-note-save')));
      await settle(tester, 10);
      expect(tester.takeException(), isNull);

      final notes = (await db.collection('fuel_voucher_notes').get()).docs;
      expect(notes.single['text'], 'Driver returned the cash');
      expect(notes.single['category'], 'Cash returned');
      expect(tester.widget<FuelChip>(find.byKey(const ValueKey('fuel-notes-chip'))).label, 'Notes (1)');
      // Notes live in the "Notes (n)" tab.
      await tester.tap(find.byKey(const ValueKey('fuel-detail-tab-notes')));
      await settle(tester, 4);
      final tile = find.byKey(ValueKey('fuel-note-${notes.single.id}'));
      expect(tile, findsOneWidget);
      // Append-only: no edit / delete controls on a note.
      expect(find.descendant(of: tile, matching: find.byType(IconButton)), findsNothing);
      expect(find.descendant(of: tile, matching: find.byType(TextButton)), findsNothing);
    });
  }

  testWidgets('who can add notes: MANAGE yes, admin yes, VIEW-only no', (tester) async {
    final db = await _fixture();
    for (final (uid, can) in [('uidMan', true), ('uidAdmin', true), ('uidView', false)]) {
      await pumpDetail(tester, db, uid, _v2);
      expect(find.byKey(const ValueKey('fuel-add-note')), can ? findsOneWidget : findsNothing, reason: uid);
    }
  });

  testWidgets('close with leftover: prompt; Skip -> "Balance note missing"; Add note -> none', (tester) async {
    final db = await _fixture();
    await pumpDetail(tester, db, 'uidMan', _v2);
    await tester.tap(find.byKey(const ValueKey('fuel-voucher-menu')));
    await settle(tester, 3);
    await tester.tap(find.byKey(const ValueKey('fuel-voucher-close')));
    await settle(tester, 4);
    expect(find.byKey(const ValueKey('fuel-close-note-prompt')), findsOneWidget);
    expect(find.text('Add a note about the remaining Rs 1,000.00?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('fuel-close-skip')));
    await settle(tester, 8);
    expect((await db.collection('fuel_vouchers').doc(_v2).get())['status'], 'closed');
    expect(find.byKey(const ValueKey('fuel-detail-note-missing')), findsOneWidget);

    surface(tester, const Size(1200, 900));
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      theme: AppTheme.light(),
      home: FuelVouchersScreen(firestoreOverride: db, currentUidOverride: 'uidMan', nowOverride: () => _now),
    ));
    await settle(tester, 10);
    expect(find.byKey(ValueKey('fuel-note-missing-$_v2')), findsOneWidget);
    expect(find.byKey(ValueKey('fuel-note-missing-$_v1')), findsNothing); // still active

    // Close the other voucher, choosing "Add note" in the prompt.
    await pumpDetail(tester, db, 'uidMan', _v1);
    await tester.tap(find.byKey(const ValueKey('fuel-voucher-menu')));
    await settle(tester, 3);
    await tester.tap(find.byKey(const ValueKey('fuel-voucher-close')));
    await settle(tester, 4);
    await tester.tap(find.byKey(const ValueKey('fuel-close-add-note')));
    await settle(tester, 4);
    await tester.enterText(find.byKey(const ValueKey('fuel-note-text')), 'Carried to CPC-003');
    await tester.tap(find.byKey(const ValueKey('fuel-note-cat-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('fuel-note-save')));
    await settle(tester, 10);
    expect((await db.collection('fuel_vouchers').doc(_v1).get())['status'], 'closed');
    expect(find.byKey(const ValueKey('fuel-detail-note-missing')), findsNothing);
    expect(tester.widget<FuelChip>(find.byKey(const ValueKey('fuel-notes-chip'))).label, 'Notes (1)');
  });
}
