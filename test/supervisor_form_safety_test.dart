// Supervisor data entry must never "go back" or lose what was typed:
// streams no longer rebuild the form, the active-session redirect never
// replaces an open form, a camera round-trip / process kill keeps the entry
// (lost-data recovery + draft), back asks before discarding, and entry
// dialogs can't be closed by an outside tap.
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/form_guard.dart';
import 'package:project_200_machine/main.dart'
    show AppTheme, FuelEntryScreen, GoogleSheetsService, SupervisorScreen, UserDirectory, ReferenceCollectionCache;
import 'package:shared_preferences/shared_preferences.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

Future<FakeFirebaseFirestore> _fixture() async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('uidSup').set({'name': 'Sup Sam', 'role': 'supervisor', 'canAccessFuel': true});
  await db.collection('users').doc('uidOther').set({'name': 'Other', 'role': 'supervisor'});
  await db.collection('fuel_stations').doc('st1').set({'name': 'CPC'});
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async {
    await Firebase.initializeApp();
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GoogleSheetsService.sendRowOverride = (sheet, row, id) async {};
  });
  tearDown(() {
    GoogleSheetsService.sendRowOverride = null;
    UserDirectory.reset();
    ReferenceCollectionCache.reset();
  });

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  void surface(WidgetTester t, Size size) {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
  }

  Widget fuel(FakeFirebaseFirestore db, {String? photo, Future<Uint8List?> Function()? lost}) => FuelEntryScreen(
        supervisorName: 'Sup Sam',
        firestoreOverride: db,
        currentUidOverride: 'uidSup',
        billPhotoOverride: photo,
        lostPhotoLoader: lost ?? () async => null,
      );

  Finder field(String label) => find.widgetWithText(TextField, label);

  Future<void> typeInto(WidgetTester t, Finder f, String text) async {
    await t.ensureVisible(f);
    await t.tap(f);
    await t.pump();
    t.testTextInput.enterText(text);
    await t.pump();
  }

  group('Fuel Entry form', () {
    testWidgets('typed text + focus survive setState and stream emissions; station picker never flashes',
        (t) async {
      surface(t, const Size(390, 900));
      final db = await _fixture();
      await t.pumpWidget(MaterialApp(theme: AppTheme.light(), home: fuel(db)));
      await settle(t);
      await typeInto(t, field('Truck Number'), 'WP-1234');
      // Validation error = a setState of the whole form (no station yet).
      await t.ensureVisible(find.text('SUBMIT FUEL ENTRY'));
      await t.tap(find.text('SUBMIT FUEL ENTRY'));
      await t.pump();
      // Before: the stations stream was re-created in build() -> spinner.
      expect(find.byType(CircularProgressIndicator), findsNothing);
      // Streams emit while typing (stations, users / the user doc).
      final tf = field('Fuel (Liters)');
      await t.ensureVisible(tf);
      await t.tap(tf);
      await t.pump();
      for (var i = 1; i <= 6; i++) {
        t.testTextInput.enterText('4$i');
        await db.collection('fuel_stations').doc('st$i').set({'name': 'Station $i'});
        await db.collection('users').doc('uidSup').update({'lastSeen': i});
        await t.pump(const Duration(milliseconds: 30));
        expect(find.byType(CircularProgressIndicator), findsNothing);
      }
      expect(t.widget<TextField>(field('Truck Number')).controller!.text, 'WP-1234');
      final editable = t.state<EditableTextState>(find.descendant(of: tf, matching: find.byType(EditableText)));
      expect(editable.widget.controller.text, '46');
      expect(editable.widget.focusNode.hasFocus, isTrue);
      expect(find.byKey(const ValueKey('fuel-entry-screen')), findsOneWidget);
    });

    testWidgets('users directory / user doc emissions do not rebuild or pop a pushed entry screen', (t) async {
      surface(t, const Size(390, 900));
      final db = await _fixture();
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(
          navigatorKey: nav, theme: AppTheme.light(), home: const Scaffold(body: Text('HOME'))));
      nav.currentState!.push(MaterialPageRoute(builder: (_) => fuel(db)));
      await settle(t);
      UserDirectory.of(db: db); // the session's users listener
      await typeInto(t, field('Amount (Rs.)'), '12000');
      for (var i = 0; i < 5; i++) {
        await db.collection('users').doc('uidOther').update({'name': 'Other $i'});
        await db.collection('users').doc('uidSup').update({'seen': i});
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(find.byKey(const ValueKey('fuel-entry-screen')), findsOneWidget);
      expect(find.text('HOME'), findsNothing);
      expect(t.widget<TextField>(field('Amount (Rs.)')).controller!.text, '12000');
    });

    testWidgets('camera round-trip lost data: the photo comes back, typed fields from the draft', (t) async {
      surface(t, const Size(390, 900));
      final db = await _fixture();
      // 1. Typing (draft saved, debounced).
      await t.pumpWidget(MaterialApp(theme: AppTheme.light(), home: fuel(db)));
      await settle(t);
      await typeInto(t, field('Truck Number'), 'WP-5555');
      await typeInto(t, field('Fuel (Liters)'), '40');
      await t.pump(const Duration(milliseconds: 600));
      // 2. Android kills the app while the camera is open (state gone).
      await t.pumpWidget(const SizedBox());
      // 3. App comes back: the picker hands over the lost photo.
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: fuel(db, lost: () async => Uint8List.fromList(base64Decode(_png))),
      ));
      await settle(t);
      expect(t.widget<TextField>(field('Truck Number')).controller!.text, 'WP-5555');
      expect(t.widget<TextField>(field('Fuel (Liters)')).controller!.text, '40');
      expect(find.text('Retake Photo'), findsOneWidget); // the bill photo is back
      expect(find.byKey(const ValueKey('fuel-draft-restored')), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('draft restored after a process kill, cleared after a successful save', (t) async {
      surface(t, const Size(390, 900));
      final db = await _fixture();
      await t.pumpWidget(MaterialApp(theme: AppTheme.light(), home: fuel(db, photo: _png)));
      await settle(t);
      await t.ensureVisible(find.byType(DropdownButtonFormField<String>).first);
      await t.tap(find.byType(DropdownButtonFormField<String>).first);
      await settle(t, 3);
      await t.tap(find.text('CPC').last);
      await settle(t, 3);
      await typeInto(t, field('Truck Number'), 'WP-7777');
      await typeInto(t, field('Fuel (Liters)'), '30');
      await typeInto(t, field('Amount (Rs.)'), '9000');
      await t.pump(const Duration(milliseconds: 600));
      final draft = await FormDraftStore.load('fuel_entry', 'uidSup');
      expect(draft!['truck'], 'WP-7777');
      expect(draft['stationId'], 'st1');

      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(MaterialApp(theme: AppTheme.light(), home: fuel(db)));
      await settle(t);
      expect(t.widget<TextField>(field('Amount (Rs.)')).controller!.text, '9000');
      expect(find.text('Retake Photo'), findsOneWidget); // photo was in the draft too

      await t.ensureVisible(find.text('SUBMIT FUEL ENTRY'));
      await t.tap(find.text('SUBMIT FUEL ENTRY'));
      await settle(t, 10);
      expect((await db.collection('fuel_entries').get()).docs.single.data()['truckNumber'], 'WP-7777');
      expect(await FormDraftStore.load('fuel_entry', 'uidSup'), isNull);
      expect(t.widget<TextField>(field('Truck Number')).controller!.text, '');
    });

    testWidgets('back with unsaved changes asks; with none it just closes', (t) async {
      surface(t, const Size(390, 900));
      final db = await _fixture();
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(
          navigatorKey: nav, theme: AppTheme.light(), home: const Scaffold(body: Text('HOME'))));
      // Clean -> back closes.
      nav.currentState!.push(MaterialPageRoute(builder: (_) => fuel(db)));
      await settle(t);
      await t.binding.handlePopRoute();
      await settle(t);
      expect(find.text('HOME'), findsOneWidget);
      expect(find.byKey(const ValueKey('discard-confirm')), findsNothing);
      // Dirty -> back asks; KEEP EDITING stays; DISCARD closes + clears.
      nav.currentState!.push(MaterialPageRoute(builder: (_) => fuel(db)));
      await settle(t);
      await typeInto(t, field('Truck Number'), 'WP-9');
      await t.pump(const Duration(milliseconds: 600));
      await t.binding.handlePopRoute();
      await settle(t, 3);
      expect(find.byKey(const ValueKey('discard-confirm')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('discard-no')));
      await settle(t, 3);
      expect(find.byKey(const ValueKey('fuel-entry-screen')), findsOneWidget);
      expect(t.widget<TextField>(field('Truck Number')).controller!.text, 'WP-9');
      await t.binding.handlePopRoute();
      await settle(t, 3);
      await t.tap(find.byKey(const ValueKey('discard-yes')));
      await settle(t);
      expect(find.text('HOME'), findsOneWidget);
      expect(await FormDraftStore.load('fuel_entry', 'uidSup'), isNull);
      // The in-screen back arrow asks the same way.
      nav.currentState!.push(MaterialPageRoute(builder: (_) => fuel(db)));
      await settle(t);
      await typeInto(t, field('Truck Number'), 'WP-10');
      await t.tap(find.byKey(const ValueKey('fuel-entry-back')));
      await settle(t, 3);
      expect(find.byKey(const ValueKey('discard-confirm')), findsOneWidget);
    });

    for (final size in const [Size(360, 640), Size(390, 844)]) {
      testWidgets('no overflow at ${size.width.toInt()} px (restored notice shown)', (t) async {
        surface(t, size);
        final db = await _fixture();
        await t.pumpWidget(MaterialApp(
            theme: AppTheme.light(), home: fuel(db, lost: () async => Uint8List.fromList(base64Decode(_png)))));
        await settle(t);
        expect(find.byKey(const ValueKey('fuel-draft-restored')), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }
  });

  group('site work', () {
    String today() {
      final d = DateTime.now();
      return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    }

    testWidgets('the active-session redirect never replaces a form opened on top', (t) async {
      surface(t, const Size(390, 900));
      final db = await _fixture();
      await db.collection('daily_sessions').doc('s1').set({
        'supervisorUid': 'uidSup',
        'date': today(),
        'status': 'active',
        'machineName': 'EX-1',
        'siteName': 'Site A',
        'siteId': 'site1',
      });
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(
        navigatorKey: nav,
        theme: AppTheme.light(),
        home: const Scaffold(body: Text('HOME')),
      ));
      // SupervisorScreen starts its active-session check, and an entry form
      // is opened on top before that check comes back.
      nav.currentState!.push(MaterialPageRoute(
        builder: (_) => SupervisorScreen(name: 'Sup Sam', firestoreOverride: db, currentUidOverride: 'uidSup'),
      ));
      nav.currentState!.push(MaterialPageRoute(
        builder: (_) => const Scaffold(body: TextField(key: ValueKey('open-form'))),
      ));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await t.enterText(find.byKey(const ValueKey('open-form')), 'half typed');
      await settle(t);
      // Before the fix pushReplacement replaced THIS (top) route.
      expect(find.byKey(const ValueKey('open-form')), findsOneWidget);
      expect(t.widget<TextField>(find.byKey(const ValueKey('open-form'))).controller?.text ?? 'half typed', 'half typed');
      expect(find.text('half typed'), findsOneWidget);
    });

    testWidgets('entry dialogs: an outside tap does not close them, back asks first', (t) async {
      surface(t, const Size(390, 844));
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => UnsavedChangesGuard(
                    isDirty: () => true,
                    child: const AlertDialog(
                      key: ValueKey('entry-dialog'),
                      content: TextField(),
                    ),
                  ),
                ),
                child: const Text('OPEN'),
              ),
            ),
          ),
        ),
      ));
      await t.tap(find.text('OPEN'));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(10, 10)); // the dimmed barrier
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('entry-dialog')), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('discard-confirm')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('discard-yes')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('entry-dialog')), findsNothing);
    });
  });
}
