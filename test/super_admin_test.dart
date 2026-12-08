// Super Admin: who may manage admin / owner accounts (UI + guarded writes
// with audit events), Add User role list by viewer, the home chip, and the
// supervisors' Map entry.
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/admin_management.dart';
import 'package:project_200_machine/main.dart';

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uSuper').set({'name': 'Sam Super', 'role': 'admin', 'isSuperAdmin': true, 'email': 's@x.lk'});
  await db.collection('users').doc('uSuper2').set({'name': 'Olga Owner', 'role': 'owner', 'isSuperAdmin': true, 'email': 'o@x.lk'});
  await db.collection('users').doc('uAdmin').set({'name': 'Andy Admin', 'role': 'admin', 'email': 'a@x.lk'});
  await db.collection('users').doc('uOwner').set({'name': 'Oscar Owner', 'role': 'owner', 'email': 'oo@x.lk'});
  await db.collection('users').doc('uSup').set({'name': 'Sue Supervisor', 'role': 'supervisor', 'email': 'su@x.lk'});
  return db;
}

Future<AdminActor> _actor(FakeFirebaseFirestore db, String uid) async {
  final d = (await db.collection('users').doc(uid).get()).data();
  return AdminActor(uid: uid, name: (d?['name'] ?? '').toString(), data: d);
}

Future<List<Map<String, dynamic>>> _events(FakeFirebaseFirestore db, String uid) async =>
    [for (final d in (await db.collection('users').doc(uid).collection('events').get()).docs) d.data()];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  tearDown(() {
    UserDirectory.reset();
    ReferenceCollectionCache.reset();
    supervisorMapScreenOverride = null;
  });

  group('rules', () {
    test('isSuperAdmin only for admin / owner with the flag', () {
      expect(isSuperAdmin({'role': 'admin', 'isSuperAdmin': true}), isTrue);
      expect(isSuperAdmin({'role': 'owner', 'isSuperAdmin': true}), isTrue);
      expect(isSuperAdmin({'role': 'admin'}), isFalse);
      expect(isSuperAdmin({'role': 'supervisor', 'isSuperAdmin': true}), isFalse);
      expect(isSuperAdmin(null), isFalse);
    });

    test('Add User role list differs by viewer', () {
      expect(addUserRoleChoices({'role': 'admin', 'isSuperAdmin': true}),
          ['supervisor', 'owner', 'field_worker', 'management', 'unloading_site', 'technical', 'admin']);
      expect(addUserRoleChoices({'role': 'admin'}), ['supervisor', 'field_worker', 'management', 'unloading_site', 'technical']);
      expect(addUserRoleChoices({'role': 'owner'}), isNot(contains('owner')));
      expect(addUserRoleChoices(null), ['supervisor', 'field_worker', 'management', 'unloading_site']);
    });

    test('admin / owner rows: Super Admin only; other rows unchanged', () {
      const admin = {'role': 'admin'};
      const superA = {'role': 'admin', 'isSuperAdmin': true};
      expect(canManageUser(admin, {'role': 'owner'}), isFalse);
      expect(canManageUser(admin, {'role': 'admin'}), isFalse);
      expect(canManageUser(admin, {'role': 'supervisor'}), isTrue);
      expect(canManageUser(superA, {'role': 'owner'}), isTrue);
    });
  });

  group('guarded actions + audit events', () {
    test('role change: Super Admin yes (event), normal admin / self no', () async {
      final db = await _fixture();
      await changeUserRole(db: db, actor: await _actor(db, 'uSuper'), targetUid: 'uSup', newRole: 'admin');
      expect((await db.collection('users').doc('uSup').get()).data()!['role'], 'admin');
      final ev = (await _events(db, 'uSup')).single;
      expect((ev['action'], ev['oldValue'], ev['newValue'], ev['actorUid'], ev['actorName']),
          ('ROLE_CHANGED', 'supervisor', 'admin', 'uSuper', 'Sam Super'));
      expect(ev['at'], isNotNull);
      expect(() async => changeUserRole(db: db, actor: await _actor(db, 'uAdmin'), targetUid: 'uOwner', newRole: 'supervisor'),
          throwsA(isA<AdminActionDenied>()));
      expect(() async => changeUserRole(db: db, actor: await _actor(db, 'uOwner'), targetUid: 'uSup', newRole: 'owner'),
          throwsA(isA<AdminActionDenied>()));
      expect(() async => changeUserRole(db: db, actor: await _actor(db, 'uSuper'), targetUid: 'uSuper', newRole: 'supervisor'),
          throwsA(isA<AdminActionDenied>()));
    });

    test('demoting a Super Admin out of admin also revokes Super Admin (two events)', () async {
      final db = await _fixture();
      await changeUserRole(db: db, actor: await _actor(db, 'uSuper'), targetUid: 'uSuper2', newRole: 'management');
      final d = (await db.collection('users').doc('uSuper2').get()).data()!;
      expect((d['role'], d['isSuperAdmin']), ('management', false));
      expect({for (final e in await _events(db, 'uSuper2')) e['action']}, {'ROLE_CHANGED', 'SUPER_ADMIN_REVOKED'});
    });

    test('promote / demote Super Admin; self-demote blocked; last Super Admin protected', () async {
      final db = await _fixture();
      final superA = await _actor(db, 'uSuper');
      await setSuperAdmin(db: db, actor: superA, targetUid: 'uAdmin', grant: true);
      expect((await db.collection('users').doc('uAdmin').get()).data()!['isSuperAdmin'], isTrue);
      expect((await _events(db, 'uAdmin')).single['action'], 'SUPER_ADMIN_GRANTED');
      await setSuperAdmin(db: db, actor: superA, targetUid: 'uAdmin', grant: false);
      expect((await _events(db, 'uAdmin')).map((e) => e['action']), containsAll(['SUPER_ADMIN_REVOKED']));
      expect(() => setSuperAdmin(db: db, actor: superA, targetUid: 'uSup', grant: true), throwsA(isA<AdminActionDenied>()));
      expect(() => setSuperAdmin(db: db, actor: superA, targetUid: 'uSuper', grant: false), throwsA(isA<AdminActionDenied>()));
      expect(() async => setSuperAdmin(db: db, actor: await _actor(db, 'uAdmin'), targetUid: 'uOwner', grant: true),
          throwsA(isA<AdminActionDenied>()));
      // Stale screen: uSuper still thinks it is Super Admin, but the DB
      // says uSuper2 is now the ONLY one — removing it is refused.
      await db.collection('users').doc('uSuper').update({'isSuperAdmin': false});
      expect(() => setSuperAdmin(db: db, actor: superA, targetUid: 'uSuper2', grant: false),
          throwsA(isA<AdminActionDenied>().having((e) => e.message, 'msg', contains('last Super Admin'))));
      expect(() => deleteUserAccount(db: db, actor: superA, targetUid: 'uSuper2'), throwsA(isA<AdminActionDenied>()));
      expect(() => setUserDisabled(db: db, actor: superA, targetUid: 'uSuper2', disabled: true), throwsA(isA<AdminActionDenied>()));
      expect((await db.collection('users').doc('uSuper2').get()).data()!['isSuperAdmin'], isTrue);
    });

    test('disable / delete an admin: Super Admin only, audited; self never', () async {
      final db = await _fixture();
      final superA = await _actor(db, 'uSuper');
      final admin = await _actor(db, 'uAdmin');
      expect(() => setUserDisabled(db: db, actor: admin, targetUid: 'uOwner', disabled: true), throwsA(isA<AdminActionDenied>()));
      expect(() => deleteUserAccount(db: db, actor: admin, targetUid: 'uOwner'), throwsA(isA<AdminActionDenied>()));
      expect(() => deleteUserAccount(db: db, actor: superA, targetUid: 'uSuper'), throwsA(isA<AdminActionDenied>()));
      await setUserDisabled(db: db, actor: superA, targetUid: 'uOwner', disabled: true);
      expect((await db.collection('users').doc('uOwner').get()).data()!['disabled'], isTrue);
      final dis = (await _events(db, 'uOwner')).single;
      expect((dis['action'], dis['oldValue'], dis['newValue']), ('USER_DISABLED', false, true));
      final ownerData = (await db.collection('users').doc('uOwner').get()).data()!;
      await deleteUserAccount(db: db, actor: superA, targetUid: 'uOwner');
      expect((await db.collection('users').doc('uOwner').get()).exists, isFalse);
      // (The fake drops a deleted doc's subcollections; real Firestore keeps
      // users/{uid}/events — so the event written with it is checked here.)
      final del = userDeletedEvent(superA, ownerData);
      expect((del['action'], (del['oldValue'] as Map)['email'], del['actorUid']), ('USER_DELETED', 'oo@x.lk', 'uSuper'));
      // A normal admin still deletes ordinary accounts, as before.
      await deleteUserAccount(db: db, actor: admin, targetUid: 'uSup');
      expect((await db.collection('users').doc('uSup').get()).exists, isFalse);
    });
  });

  group('Manage Users UI', () {
    Future<FakeFirebaseFirestore> pump(WidgetTester t, String me, {Size size = const Size(1200, 900), FakeFirebaseFirestore? db}) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final fdb = db ?? await _fixture();
      await t.pumpWidget(MaterialApp(theme: AppTheme.light(), home: ManageUsersScreen(firestoreOverride: fdb, currentUidOverride: me)));
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      return fdb;
    }

    testWidgets('normal admin: admin / owner rows read-only, badges shown, no Admins filter', (t) async {
      await pump(t, 'uAdmin');
      for (final u in ['uSuper', 'uSuper2', 'uOwner']) {
        expect(find.byKey(ValueKey('delete-user-$u')), findsNothing, reason: u);
        expect(find.byKey(ValueKey('manage-users-edit-name-$u')), findsNothing, reason: u);
        expect(find.byKey(ValueKey('admin-menu-$u')), findsNothing, reason: u);
      }
      expect(find.byKey(const ValueKey('super-admin-badge-uSuper')), findsOneWidget);
      expect(find.byKey(const ValueKey('super-admin-badge-uAdmin')), findsNothing);
      expect(find.byKey(const ValueKey('delete-user-uSup')), findsOneWidget); // unchanged for ordinary rows
      expect(find.text('ADMINS'), findsNothing);
    });

    testWidgets('owner without the flag: same read-only admin rows', (t) async {
      await pump(t, 'uOwner');
      expect(find.byKey(const ValueKey('delete-user-uAdmin')), findsNothing);
      expect(find.byKey(const ValueKey('admin-menu-uAdmin')), findsNothing);
    });

    testWidgets('Super Admin: Admins filter, role change / promote / disable / delete with confirmations', (t) async {
      final db = await pump(t, 'uSuper');
      await t.tap(find.text('ADMINS'));
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('manage-users-row-uSup')), findsNothing);
      expect(find.byKey(const ValueKey('manage-users-row-uOwner')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-menu-uSuper')), findsNothing); // never on self

      // Change role of an owner -> supervisor.
      await t.tap(find.byKey(const ValueKey('admin-menu-uOwner')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('admin-menu-role-uOwner')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('change-role-supervisor')));
      await t.pumpAndSettle();
      expect(find.textContaining('Oscar Owner'), findsWidgets); // confirm names the target
      await t.tap(find.byKey(const ValueKey('admin-action-confirm-yes')));
      await t.pumpAndSettle();
      expect((await db.collection('users').doc('uOwner').get()).data()!['role'], 'supervisor');

      // Promote an admin.
      await t.tap(find.byKey(const ValueKey('admin-menu-uAdmin')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('admin-menu-grant-uAdmin')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('admin-action-confirm-yes')));
      await t.pumpAndSettle();
      expect((await db.collection('users').doc('uAdmin').get()).data()!['isSuperAdmin'], isTrue);
      expect(find.byKey(const ValueKey('super-admin-badge-uAdmin')), findsOneWidget);

      // Disable it.
      await t.tap(find.byKey(const ValueKey('admin-menu-uAdmin')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('admin-menu-disable-uAdmin')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('admin-action-confirm-yes')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('disabled-badge-uAdmin')), findsOneWidget);

      // Delete the other Super Admin (still 2 active: uSuper + uAdmin? uAdmin is disabled -> uSuper + uSuper2).
      await t.ensureVisible(find.byKey(const ValueKey('delete-user-uSuper2')));
      await t.tap(find.byKey(const ValueKey('delete-user-uSuper2')));
      await t.pumpAndSettle();
      expect(find.text('Delete Olga Owner?'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('delete-user-confirm-uSuper2')));
      await t.pumpAndSettle();
      expect((await db.collection('users').doc('uSuper2').get()).exists, isFalse);
      final actions = {
        for (final u in ['uOwner', 'uAdmin']) ...[for (final e in await _events(db, u)) e['action']],
      };
      expect(actions, containsAll(['ROLE_CHANGED', 'SUPER_ADMIN_GRANTED', 'USER_DISABLED']));
    });

    for (final size in const [Size(390, 844), Size(1200, 900)]) {
      testWidgets('no overflow at ${size.width.toInt()} px (Super Admin view)', (t) async {
        await pump(t, 'uSuper', size: size);
        expect(t.takeException(), isNull);
      });
    }
  });

  group('Add User', () {
    Future<void> pumpAdd(WidgetTester t, FakeFirebaseFirestore db, String me, {Future<String> Function(String, String)? create}) async {
      t.view.physicalSize = const Size(1200, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: AddUserScreen(firestoreOverride: db, currentUidOverride: me, createAuthAccountOverride: create),
      ));
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('normal admin: no Admin / Owner roles', (t) async {
      final db = await _fixture();
      await pumpAdd(t, db, 'uAdmin');
      expect(find.byKey(const ValueKey('add-user-role-admin')), findsNothing);
      expect(find.byKey(const ValueKey('add-user-role-owner')), findsNothing);
      expect(find.byKey(const ValueKey('add-user-role-technical')), findsOneWidget);
    });

    testWidgets('Super Admin creates an admin: same flow, ADMIN_CREATED event, no password stored', (t) async {
      final db = await _fixture();
      await pumpAdd(t, db, 'uSuper', create: (email, pw) async => 'uNew');
      expect(find.byKey(const ValueKey('add-user-role-owner')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('add-user-role-admin')));
      await t.pump();
      await t.enterText(find.widgetWithText(TextField, 'Full Name'), 'Nina New');
      await t.enterText(find.widgetWithText(TextField, 'Email'), 'nina@x.lk');
      await t.enterText(find.widgetWithText(TextField, 'Password (min 6 characters)'), 'secret123');
      final create = find.text('CREATE ACCOUNT');
      await t.ensureVisible(create);
      await t.tap(create);
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      final d = (await db.collection('users').doc('uNew').get()).data()!;
      expect((d['role'], d['name'], d['email']), ('admin', 'NINA NEW', 'nina@x.lk'));
      expect(d.containsKey('password'), isFalse);
      expect(d['isSuperAdmin'], isNull);
      final ev = (await _events(db, 'uNew')).single;
      expect((ev['action'], ev['newValue'], ev['actorUid']), ('ADMIN_CREATED', 'admin', 'uSuper'));
      expect(ev.values.contains('secret123'), isFalse);
    });
  });

  group('home chip', () {
    testWidgets('Super Admin chip only for a Super Admin', (t) async {
      await t.pumpWidget(const MaterialApp(
          home: Scaffold(body: SuperAdminHomeBadge(userDataOverride: {'role': 'admin', 'isSuperAdmin': true}))));
      expect(find.byKey(const ValueKey('my-super-admin-chip')), findsOneWidget);
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: SuperAdminHomeBadge(userDataOverride: {'role': 'admin'}))));
      expect(find.byKey(const ValueKey('my-super-admin-chip')), findsNothing);
    });
  });

  group('supervisor map', () {
    for (final size in const [Size(360, 640), Size(390, 844), Size(1200, 900)]) {
      testWidgets('chooser has a Map entry that opens the map (${size.width.toInt()} px)', (t) async {
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        supervisorMapScreenOverride = (_) => const Scaffold(body: Text('MAP SCREEN'));
        await t.pumpWidget(MaterialApp(
          theme: AppTheme.light(),
          home: SupervisorChoiceScreen(name: 'Sue', destinations: const ['site', 'fuel'], onSelected: (_) {}),
        ));
        expect(t.takeException(), isNull);
        await t.ensureVisible(find.byKey(const ValueKey('supervisor-choice-map')));
        await t.tap(find.byKey(const ValueKey('supervisor-choice-map')));
        await t.pumpAndSettle();
        expect(find.text('MAP SCREEN'), findsOneWidget);
      });
    }

    testWidgets('Site Work header has the Map icon', (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      supervisorMapScreenOverride = (_) => const Scaffold(body: Text('MAP SCREEN'));
      final db = await _fixture();
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: SupervisorScreen(name: 'Sue', firestoreOverride: db, currentUidOverride: 'uSup'),
      ));
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(t.takeException(), isNull);
      await t.tap(find.byKey(const ValueKey('supervisor-map')));
      await t.pumpAndSettle();
      expect(find.text('MAP SCREEN'), findsOneWidget);
    });
  });
}
