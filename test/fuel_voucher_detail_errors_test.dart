// Voucher detail never spins forever when a query fails: whatever loaded is
// shown, plus an error row with the real error text and a Retry button.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/fuel_logic.dart';
import 'package:project_200_machine/fuel_screens.dart';
import 'package:project_200_machine/main.dart' show AppTheme;

final _vid = voucherDocId('CPC-001');

FirebaseException _indexError() => FirebaseException(
      plugin: 'cloud_firestore',
      code: 'failed-precondition',
      message: 'The query requires an index.',
    );

// Fails notes / truck history (and optionally the voucher read) until
// [failing] is switched off.
class _FlakyRepo extends FuelRepo {
  bool failing = true;
  bool failVoucher = false;
  _FlakyRepo(super.db);

  @override
  Future<FuelVoucher?> voucher(String id) {
    if (failing && failVoucher) return Future.error(FirebaseException(plugin: 'cloud_firestore', code: 'unavailable', message: 'offline'));
    return super.voucher(id);
  }

  @override
  Future<List<FuelVoucherNote>> notesForVoucher(String voucherId) =>
      failing ? Future.error(FirebaseException(plugin: 'cloud_firestore', code: 'permission-denied', message: 'Missing or insufficient permissions.')) : super.notesForVoucher(voucherId);

  @override
  Future<List<FuelFill>> fillsForTruck(String vehicleId, {int limit = 100}) =>
      failing ? Future.error(_indexError()) : super.fillsForTruck(vehicleId, limit: limit);
}

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidAdmin').set({'name': 'Admin', 'role': 'admin'});
  await FuelRepo(db).createVoucher(
      voucherNo: 'CPC-001', station: 'Kandy', totalAmount: 10000, issuedDate: DateTime.utc(2026, 11, 1), uid: 'uidAdmin', name: 'Admin');
  await db.collection('fuel_fills').doc('a').set({
    'voucherId': _vid,
    'voucherNo': 'CPC-001',
    'vehicleId': 't1',
    'vehicleNumber': 'WP-1111',
    'litres': 10,
    'amount': 3000,
    'pricePerLitre': 300,
    'fullTank': true,
    'kmAtFill': 1000,
    'kmSource': 'gps',
    'kmStale': false,
    'filledAt': Timestamp.fromDate(DateTime.utc(2026, 11, 3, 4)),
    'status': 'ok',
  });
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

  Future<_FlakyRepo> pump(WidgetTester tester, Size size, {bool failVoucher = false}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = await _fixture();
    final repo = _FlakyRepo(db)..failVoucher = failVoucher;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: FuelVoucherDetailScreen(
        voucherId: _vid,
        firestoreOverride: db,
        currentUidOverride: 'uidAdmin',
        nowOverride: () => DateTime(2026, 11, 20),
        repoOverride: repo,
      ),
    ));
    await settle(tester);
    return repo;
  }

  for (final size in [const Size(390, 844), const Size(1200, 900)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('notes + truck history fail: data shown, error row with real text, Retry recovers ($label)',
        (tester) async {
      final repo = await pump(tester, size);
      expect(tester.takeException(), isNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      // What loaded is shown: voucher card + its fill.
      final bal = find.descendant(of: find.byKey(ValueKey('fuel-voucher-balance-$_vid')), matching: find.byType(Text));
      expect(tester.widget<Text>(bal).data, 'Rs 7,000.00');
      final text = tester.widget<Text>(find.byKey(const ValueKey('fuel-detail-load-error-text'))).data!;
      expect(text, contains('Notes — permission-denied: Missing or insufficient permissions.'));
      expect(text, contains('Truck history (t1) — failed-precondition: The query requires an index.'));

      repo.failing = false;
      await tester.tap(find.byKey(const ValueKey('fuel-detail-retry')));
      await settle(tester);
      expect(find.byKey(const ValueKey('fuel-detail-load-error')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('voucher read fails: error row + Retry instead of a spinner', (tester) async {
    final repo = await pump(tester, const Size(390, 844), failVoucher: true);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Voucher not found.'), findsNothing);
    expect(tester.widget<Text>(find.byKey(const ValueKey('fuel-detail-load-error-text'))).data,
        contains('Voucher — unavailable: offline'));
    repo.failing = false;
    await tester.tap(find.byKey(const ValueKey('fuel-detail-retry')));
    await settle(tester);
    expect(find.byKey(ValueKey('fuel-voucher-balance-$_vid')), findsOneWidget);
    expect(find.byKey(const ValueKey('fuel-detail-load-error')), findsNothing);
  });
}
