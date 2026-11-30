// Vehicle Registration compact layout: search + results list at the top of
// the Truck Registration tab, Add Truck form collapsed by default (fields and
// saving unchanged), compact 40-48dp rows, no overflow at phone / web widths.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidD1').set({'name': 'Driver One', 'role': 'driver'});
  for (var i = 1; i <= 30; i++) {
    await db.collection('trucks').doc('t$i').set({
      'truckNumber': 'WP-${i.toString().padLeft(4, '0')}',
      'isCompanyTruck': i.isEven,
      'cubeCapacity': i == 7 ? 12.5 : null,
      'assignedDriverName': i == 7 ? 'Driver One' : null,
      'assignedDriverUid': i == 7 ? 'uidD1' : null,
      'createdAt': Timestamp.fromDate(DateTime(2026, 1, 1).add(Duration(hours: i))),
    });
  }
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  Future<void> settle(WidgetTester tester, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  // Bike / QR tabs read FirebaseFirestore.instance, which has no backend in
  // tests: drain those plugin errors but fail on any layout overflow.
  void expectNoOverflow(WidgetTester tester) {
    Object? e;
    while ((e = tester.takeException()) != null) {
      expect('$e', isNot(contains('overflowed')), reason: '$e');
      expect(e, isNot(isA<StackOverflowError>()));
    }
  }

  for (final size in [const Size(390, 844), const Size(1200, 800)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';

    testWidgets('Vehicle Registration compact: search results at top, add works ($label)',
        (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final db = await _fixture();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: VehicleRegistrationScreen(firestoreOverride: db),
      ));
      await settle(tester);
      expect(tester.takeException(), isNull);

      // Add form collapsed by default; search box + list at the top.
      expect(find.text('ADD TRUCK'), findsNothing);
      final search = find.byKey(const ValueKey('vr-truck-search'));
      expect(tester.getTopLeft(search).dy, lessThan(200));
      expect(tester.getSize(search).height, 40);
      expect(find.text('30 trucks'), findsOneWidget);
      expect(find.byKey(const ValueKey('manage-trucks-ownership-link')), findsOneWidget);
      // The inner "Manage Trucks" app bar is gone inside Vehicle Registration.
      expect(find.text('Manage Trucks'), findsNothing);

      // Search: the matching truck is the first row, near the top.
      await tester.enterText(search, 'wp-0007');
      await settle(tester, 2);
      final row = find.byKey(const ValueKey('vr-truck-row-t7'));
      expect(row, findsOneWidget);
      expect(find.byKey(const ValueKey('vr-truck-row-t8')), findsNothing);
      expect(tester.getTopLeft(row).dy, lessThan(400));
      final rowHeight = tester.getSize(row).height;
      expect(rowHeight, inInclusiveRange(40, 48));
      expect(
        find.descendant(of: row, matching: find.text('Driver: Driver One · Private · Cube 12.5')),
        findsOneWidget,
      );
      expect(find.textContaining('1 of 30 trucks match'), findsOneWidget);
      // Delete icon keeps a 40x40 tap target.
      final del = find.descendant(of: row, matching: find.byType(IconButton));
      expect(tester.getSize(del), const Size(40, 40));

      // Open the Add form, save a Company truck with cube capacity.
      await tester.tap(find.byKey(const ValueKey('vr-add-truck-toggle')));
      await settle(tester, 2);
      expect(tester.takeException(), isNull);
      await tester.enterText(find.widgetWithText(TextField, 'Truck Number / Plate'), 'co-0100');
      await tester.enterText(find.widgetWithText(TextField, 'Cube Capacity (optional)'), '14');
      final submit = find.byKey(const ValueKey('vr-add-truck-submit'));
      expect(tester.getSize(submit).height, 40);

      // Not saved without Company / Private (validation unchanged).
      await tester.tap(submit);
      await settle(tester, 4);
      expect(find.text('Please choose Company or Private.'), findsOneWidget);

      final choice = find.byType(TruckOwnershipChoice);
      expect(tester.getSize(choice).height, greaterThanOrEqualTo(40));
      await tester.tap(find.byKey(const ValueKey('add-truck-ownership-company')));
      await settle(tester, 1);
      await tester.tap(submit);
      await settle(tester, 6);
      var saved = (await db.collection('trucks').where('truckNumber', isEqualTo: 'CO-0100').get()).docs;
      expect(saved, hasLength(1));
      expect(saved.single['isCompanyTruck'], isTrue);
      expect(saved.single['cubeCapacity'], 14.0);

      // ...and a Private one.
      await tester.enterText(find.widgetWithText(TextField, 'Truck Number / Plate'), 'pv-0100');
      await tester.tap(find.byKey(const ValueKey('add-truck-ownership-private')));
      await settle(tester, 1);
      await tester.tap(submit);
      await settle(tester, 6);
      saved = (await db.collection('trucks').where('truckNumber', isEqualTo: 'PV-0100').get()).docs;
      expect(saved.single['isCompanyTruck'], isFalse);
      expect(tester.takeException(), isNull);

      // Collapse again.
      await tester.tap(find.byKey(const ValueKey('vr-add-truck-toggle')));
      await settle(tester, 2);
      expect(find.byKey(const ValueKey('vr-add-truck-submit')), findsNothing);

      // Truck / Bike switch: 40dp.
      expect(tester.getSize(find.byKey(const ValueKey('vr-vehicle-type-switch'))).height, 40);
      await tester.tap(find.text('Bike'));
      await settle(tester, 3);
      expectNoOverflow(tester);
      expect(find.byType(BikeManagementScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('vr-bike-search')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('vr-add-bike-toggle')));
      await settle(tester, 2);
      expectNoOverflow(tester);
      expect(find.text('ADD BIKE'), findsOneWidget);
      expect(find.text('Is Company Bike?'), findsOneWidget);
      await tester.tap(find.text('Truck'));
      await settle(tester, 3);
      expectNoOverflow(tester);
      expect(find.byKey(const ValueKey('vr-truck-search')), findsOneWidget);

      // QR Generate tab still opens.
      await tester.tap(find.text('QR Generate'));
      await settle(tester, 4);
      expectNoOverflow(tester);
      expect(find.text('Select Truck'), findsOneWidget);
    });
  }

  testWidgets('standalone Manage Trucks keeps its original layout', (tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = await _fixture();
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: TruckManagementScreen(firestoreOverride: db),
    ));
    await settle(tester);
    expect(find.text('Manage Trucks'), findsOneWidget);
    expect(find.text('ADD TRUCK'), findsOneWidget);
    expect(find.byKey(const ValueKey('vr-truck-search')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
