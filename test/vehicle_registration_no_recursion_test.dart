// Vehicle Registration (web release "Stack Overflow - Maximum call stack size
// exceeded"): _TruckManagementScreenState._db used to fall back to itself
// (`widget.firestoreOverride ?? _db`), so every production open — which
// passes no override — recursed forever on the first build.
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });

  Future<void> settle(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  void surface(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  // Drains every exception the frame reported; fails on a stack overflow.
  // (Without a live Firebase backend, FirebaseFirestore.instance streams may
  // report plugin errors in tests — those are not what this test is about.)
  void expectNoStackOverflow(WidgetTester tester) {
    Object? e;
    while ((e = tester.takeException()) != null) {
      expect(e, isNot(isA<StackOverflowError>()), reason: '$e');
      expect('$e', isNot(contains('Stack Overflow')));
      expect('$e', isNot(contains('Maximum call stack')));
    }
  }

  for (final size in [const Size(390, 844), const Size(1200, 1600)]) {
    final label = '${size.width.toInt()}x${size.height.toInt()}';

    testWidgets('Vehicle Registration opens (production, no override) — no recursion ($label)',
        (tester) async {
      surface(tester, size);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: const VehicleRegistrationScreen(),
      ));
      await settle(tester, 3);
      expectNoStackOverflow(tester);
      expect(find.text('Vehicle Registration'), findsOneWidget);
      expect(find.byKey(const ValueKey('vr-truck-search')), findsOneWidget);
      // The Add Truck form is collapsed by default (compact layout).
      await tester.tap(find.byKey(const ValueKey('vr-add-truck-toggle')));
      await settle(tester, 2);
      expectNoStackOverflow(tester);
      expect(find.text('Truck Number / Plate'), findsOneWidget);
      expect(find.text('ADD TRUCK'), findsOneWidget);

      // Fill fields, pick Company, press ADD TRUCK — the getter runs again.
      await tester.enterText(find.widgetWithText(TextField, 'Truck Number / Plate'), 'wp-1234');
      await tester.tap(find.byKey(const ValueKey('add-truck-ownership-company')));
      await settle(tester, 2);
      await tester.tap(find.text('ADD TRUCK'));
      await settle(tester, 3);
      expectNoStackOverflow(tester);

      // Bike tab and back still fine.
      await tester.tap(find.text('Bike'));
      await settle(tester, 3);
      expectNoStackOverflow(tester);
      await tester.tap(find.text('Truck'));
      await settle(tester, 3);
      expectNoStackOverflow(tester);
    });

    testWidgets('Truck form saves Company / Private with fake Firestore ($label)', (tester) async {
      surface(tester, size);
      final db = FakeFirebaseFirestore();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: TruckManagementScreen(firestoreOverride: db),
      ));
      await settle(tester, 5);
      expectNoStackOverflow(tester);

      Future<void> addTruck(String number, String ownershipKey) async {
        await tester.enterText(find.widgetWithText(TextField, 'Truck Number / Plate'), number);
        await tester.enterText(find.widgetWithText(TextField, 'Cube Capacity (optional)'), '12');
        final choice = find.byKey(ValueKey(ownershipKey));
        await tester.ensureVisible(choice);
        await tester.tap(choice);
        await settle(tester, 2);
        final add = find.text('ADD TRUCK');
        await tester.ensureVisible(add);
        await tester.tap(add);
        await settle(tester, 10);
        expectNoStackOverflow(tester);
      }

      await addTruck('CO-0001', 'add-truck-ownership-company');
      await addTruck('PV-0001', 'add-truck-ownership-private');

      final docs = {
        for (final d in (await db.collection('trucks').get()).docs)
          d.data()['truckNumber']: d.data(),
      };
      expect(docs.keys, containsAll(['CO-0001', 'PV-0001']));
      expect(docs['CO-0001']!['isCompanyTruck'], isTrue);
      expect(docs['PV-0001']!['isCompanyTruck'], isFalse);
      expect(docs['CO-0001']!['cubeCapacity'], 12.0);
      // Saved trucks show in the list on the same screen.
      expect(find.text('CO-0001'), findsWidgets);
    });
  }
}
