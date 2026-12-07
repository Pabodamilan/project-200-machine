// User names: admin / owner rename (validation, write + audit event), the
// current name shown everywhere by uid (displayNameFor / UserDirectory),
// and the Manage Users typing fix (text + focus survive stream updates).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/fuel_logic.dart';
import 'package:project_200_machine/fuel_screens.dart' show fuelFillColumns;
import 'package:project_200_machine/main.dart';
import 'package:project_200_machine/service_details.dart';

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uAdmin').set({'name': 'Admin Ann', 'role': 'admin', 'email': 'ann@x.lk'});
  await db.collection('users').doc('uMgr').set({'name': 'Manager Max', 'role': 'management', 'email': 'max@x.lk'});
  await db.collection('users').doc('uTech').set({'name': 'Tech Tom', 'role': 'technical', 'email': 'tom@x.lk'});
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(() {
    UserDirectory.reset();
    ReferenceCollectionCache.reset();
  });

  group('name rules', () {
    test('validation: required, min 2, max 60', () {
      expect(validateUserName(''), 'Name is required.');
      expect(validateUserName('   '), 'Name is required.');
      expect(validateUserName('A'), contains('At least 2'));
      expect(validateUserName('x' * 61), contains('At most 60'));
      expect(validateUserName('  Tom  '), isNull);
      expect(validateUserName('x' * 60), isNull);
    });

    test('duplicate is a warning helper (case / spaces ignored)', () {
      expect(userNameTaken('tech   TOM', ['Tech Tom', 'Admin Ann']), isTrue);
      expect(userNameTaken('Thomas', ['Tech Tom']), isFalse);
    });

    test('save writes name + updatedAt / updatedBy + USER_NAME_CHANGED event; email untouched', () async {
      final db = await _fixture();
      await saveUserName(
          db: db, userId: 'uTech', oldName: 'Tech Tom', newName: '  Thomas Perera ', actorUid: 'uAdmin', actorName: 'Admin Ann');
      final d = (await db.collection('users').doc('uTech').get()).data()!;
      expect(d['name'], 'Thomas Perera');
      expect(d['email'], 'tom@x.lk');
      expect(d['role'], 'technical');
      expect(d['updatedBy'], 'uAdmin');
      expect(d['updatedAt'], isA<Timestamp>());
      final ev = (await db.collection('users').doc('uTech').collection('events').get()).docs.single.data();
      expect((ev['action'], ev['oldName'], ev['newName'], ev['actorUid'], ev['actorName']),
          ('USER_NAME_CHANGED', 'Tech Tom', 'Thomas Perera', 'uAdmin', 'Admin Ann'));
      expect(ev['at'], isA<Timestamp>());
      expect(() => saveUserName(db: db, userId: 'uTech', oldName: 'x', newName: 'A', actorUid: 'u', actorName: 'n'),
          throwsArgumentError);
    });
  });

  group('displayNameFor', () {
    testWidgets('current name by uid; stored when unknown / null uid / no directory', (t) async {
      final db = await _fixture();
      UserDirectory.of(db: db);
      await t.pump(const Duration(milliseconds: 50));
      expect(displayNameFor('uTech', 'Old Tom', db: db), 'Tech Tom');
      expect(displayNameFor('nobody', 'Old Tom', db: db), 'Old Tom');
      expect(displayNameFor(null, 'Old Tom', db: db), 'Old Tom');
      expect(displayNameFor(null, null, db: db), '-');
      expect(displayNameFor(null, '', db: db, fallback: ''), '');
      // No session directory (signed out / tests without one): stored copy.
      expect(displayNameFor('uTech', 'Old Tom'), 'Old Tom');
    });

    testWidgets('directory denied: stored names, nothing guessed', (t) async {
      final db = await _fixture();
      final dir = UserDirectory.of(db: db);
      dir.denied = true; // what the listener sets on permission-denied
      // (names never loaded in this case)
      expect(resolvePersonName(storedName: 'Old Tom', uid: 'uTech', namesByUid: const {}), 'Old Tom');
      expect(resolvePersonName(uid: 'uTech', namesByUid: const {}), '-');
    });

    testWidgets('after a rename the NEW name shows without rewriting any record', (t) async {
      final db = await _fixture();
      final dir = UserDirectory.of(db: db);
      await t.pump(const Duration(milliseconds: 50));
      // A history row (repair progress note style), a fuel table / export
      // cell and a Service Details export row — all store the OLD name.
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: UserNameText(uid: 'uTech', storedName: 'Tech Tom', db: db, prefix: 'Fixed hose — ', key: const ValueKey('note')),
        ),
      ));
      expect(find.text('Fixed hose — Tech Tom'), findsOneWidget);
      await saveUserName(db: db, userId: 'uTech', oldName: 'Tech Tom', newName: 'Thomas Perera', actorUid: 'uAdmin', actorName: 'Admin Ann');
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('Fixed hose — Thomas Perera'), findsOneWidget);
      expect(dir.nameOf('uTech', storedName: 'Tech Tom'), 'Thomas Perera');

      final fill = FuelFill(
          id: 'f1', voucherId: 'v', vehicleId: 't', litres: 10, amount: 3000, filledAt: DateTime(2026, 12, 1),
          enteredByUid: 'uTech', enteredByName: 'Tech Tom');
      final enteredBy = fuelFillColumns(db: db).firstWhere((c) => c.label == 'Entered by');
      expect(enteredBy.exportValue!(fill), 'Thomas Perera');

      final row = buildServiceDetailRow('r1', {
        'recordNo': 'SVC-1',
        'vehicleNumber': 'WP-1',
        'status': 'APPROVED',
        'submittedBy': 'uTech',
        'submittedByName': 'Tech Tom',
        'serviceDate': Timestamp.fromDate(DateTime(2026, 12, 1)),
      });
      final export = buildServiceViewExport(
          rows: [row], nameOf: (u, s) => dir.nameOf(u, storedName: s), filters: const [], generatedBy: '-', now: DateTime(2026, 12, 7));
      expect(export.table.rows.first[export.table.headers.indexOf('Submitted by')], 'Thomas Perera');
      // The records themselves were never touched.
      expect(fill.enteredByName, 'Tech Tom');
      expect(row.d.doneByName, 'Tech Tom');
    });
  });

  group('Manage Users', () {
    Future<FakeFirebaseFirestore> pump(WidgetTester t, String me, {Size size = const Size(1200, 900), FakeFirebaseFirestore? db}) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final fdb = db ?? await _fixture();
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: ManageUsersScreen(firestoreOverride: fdb, currentUidOverride: me),
      ));
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      return fdb;
    }

    testWidgets('edit name: admin / owner only', (t) async {
      await pump(t, 'uAdmin');
      expect(find.byKey(const ValueKey('manage-users-edit-name-uTech')), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      final db = await _fixture();
      await db.collection('users').doc('uOwner').set({'name': 'Owner Olga', 'role': 'owner'});
      await pump(t, 'uOwner', db: db);
      expect(find.byKey(const ValueKey('manage-users-edit-name-uTech')), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await pump(t, 'uMgr');
      expect(find.byKey(const ValueKey('manage-users-edit-name-uTech')), findsNothing);
      await t.pumpWidget(const SizedBox());
      await pump(t, 'uTech');
      expect(find.byKey(const ValueKey('manage-users-edit-name-uTech')), findsNothing);
    });

    testWidgets('rename via the dialog: validation, duplicate warning, list + search show the new name', (t) async {
      final db = await pump(t, 'uAdmin');
      await t.tap(find.byKey(const ValueKey('manage-users-edit-name-uTech')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('edit-user-name-dialog')), findsOneWidget);
      expect(find.text('Tech Tom'), findsWidgets); // pre-filled
      await t.enterText(find.byKey(const ValueKey('edit-user-name-field')), 'A');
      await t.tap(find.byKey(const ValueKey('edit-user-name-save')));
      await t.pump();
      expect(find.text('At least 2 characters.'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('edit-user-name-field')), 'admin ann');
      await t.pump();
      expect(find.byKey(const ValueKey('edit-user-name-duplicate')), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('edit-user-name-field')), 'Thomas Perera');
      await t.pump();
      expect(find.byKey(const ValueKey('edit-user-name-duplicate')), findsNothing);
      await t.tap(find.byKey(const ValueKey('edit-user-name-save')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('edit-user-name-dialog')), findsNothing);
      expect(t.widget<Text>(find.byKey(const ValueKey('manage-users-name-uTech'))).data, 'Thomas Perera');
      final ev = await db.collection('users').doc('uTech').collection('events').get();
      expect(ev.docs.single.data()['newName'], 'Thomas Perera');
      // Search matches the new name immediately.
      await t.enterText(find.byKey(const ValueKey('manage-users-search')), 'perera');
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('manage-users-row-uTech')), findsOneWidget);
      expect(find.byKey(const ValueKey('manage-users-row-uAdmin')), findsNothing);
    });

    testWidgets('typing: text and focus survive while the users stream emits', (t) async {
      final db = await pump(t, 'uAdmin');
      final field = find.byKey(const ValueKey('manage-users-search'));
      await t.tap(field);
      await t.pump();
      const long = 'search for a fairly long text while users change';
      for (var i = 1; i <= long.length; i++) {
        t.testTextInput.enterText(long.substring(0, i));
        if (i % 6 == 0) {
          // Another admin edits users meanwhile: the stream emits.
          await db.collection('users').doc('uTech').update({'phone': '07$i'});
        }
        await t.pump(const Duration(milliseconds: 20));
      }
      await t.pump(const Duration(milliseconds: 300));
      final tf = t.widget<TextField>(field);
      expect(tf.controller!.text, long);
      final editable = t.state<EditableTextState>(find.descendant(of: field, matching: find.byType(EditableText)));
      expect(editable.widget.focusNode.hasFocus, isTrue);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('typing in the Edit name dialog keeps text + focus while the stream emits', (t) async {
      final db = await pump(t, 'uAdmin');
      await t.tap(find.byKey(const ValueKey('manage-users-edit-name-uTech')));
      await t.pumpAndSettle();
      final field = find.byKey(const ValueKey('edit-user-name-field'));
      const long = 'Thomas Anthony Perera Wickramasinghe';
      for (var i = 1; i <= long.length; i++) {
        t.testTextInput.enterText(long.substring(0, i));
        if (i % 5 == 0) await db.collection('users').doc('uMgr').update({'phone': '07$i'});
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(t.widget<TextField>(field).controller!.text, long);
      expect(t.state<EditableTextState>(find.descendant(of: field, matching: find.byType(EditableText))).widget.focusNode.hasFocus,
          isTrue);
    });

    for (final size in const [Size(390, 844), Size(1200, 900)]) {
      testWidgets('no overflow at ${size.width.toInt()} px', (t) async {
        await pump(t, 'uAdmin', size: size);
        expect(t.takeException(), isNull);
        await t.tap(find.byKey(const ValueKey('manage-users-edit-name-uTech')));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      });
    }
  });
}
