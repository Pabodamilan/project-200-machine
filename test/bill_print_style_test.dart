// Central print style of the Loading Bill (settings/loadingBillPrint):
// defaults, Save (settingsVersion + 1), the Print Bill screen reading it
// fresh at open and at Print, the offline cache, who sees the controls,
// the one-time "use this phone's settings" offer, layout.
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/bill_print_style.dart';
import 'package:project_200_machine/bill_print_style_screen.dart';
import 'package:project_200_machine/loading_bill.dart';
import 'package:project_200_machine/receipt_printer.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakePrinter implements ReceiptPrinter {
  final sent = <(String, Uint8List)>[];
  @override
  bool get isSupported => true;
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<List<PrinterDevice>> pairedDevices() async => const [PrinterDevice('Qsprinter', 'AA:BB')];
  @override
  Future<void> printBytes(String address, Uint8List bytes) async => sent.add((address, bytes));
}

// The settings doc cannot be read (offline / denied); everything else works.
class OfflineStyleDb extends FakeFirebaseFirestore {
  @override
  CollectionReference<Map<String, dynamic>> collection(String path) {
    if (path == kSettingsCollection) {
      throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable', message: 'offline');
    }
    return super.collection(path);
  }
}

const device = PrinterSettings(printerAddress: 'AA:BB', printerName: 'Qsprinter');

String ascii(Uint8List b) => String.fromCharCodes(b.where((c) => c >= 0x20 && c <= 0x7E || c == 0x0A));

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> tapKey(WidgetTester t, String key) async {
  final f = find.byKey(ValueKey(key));
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
}

Future<void> confirm(WidgetTester t) async {
  await t.pumpAndSettle();
  await t.tap(find.byKey(const ValueKey('style-confirm-ok')));
  await settle(t);
}

Future<int> saveCentral(FirebaseFirestore db, PrinterSettings s) => BillPrintStyleService(db).save(s, uid: 'adm', name: 'Admin');

Future<Map<String, dynamic>?> styleDoc(FirebaseFirestore db) async =>
    (await db.collection('settings').doc('loadingBillPrint').get()).data();

Future<T> seedLoad<T extends FakeFirebaseFirestore>(T db) async {
  await db.collection('users').doc('sup1').set({'name': 'Sup', 'role': 'supervisor'});
  await db.collection('daily_sessions').doc('s1').set({'supervisorUid': 'sup1', 'date': '2026-12-27'});
  await db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1').set(load);
  return db;
}

const load = {
  'isLoadingCategory': true,
  'truckNumber': 'LM-6435',
  'billNumber': '4711',
  'category': 'EX-SOIL',
  'unloadingSiteName': 'KELANI YARD',
};

Widget billScreen(FirebaseFirestore db, FakePrinter printer) => MaterialApp(
  home: LoadingBillScreen(
    sessionId: 's1',
    recordId: 'r1',
    record: load,
    loadingSiteId: 'site1',
    loadingSiteName: 'SITE A',
    supervisorName: 'SUP ONE',
    firestoreOverride: db,
    currentUidOverride: 'sup1',
    isWebOverride: false,
    printerOverride: printer,
    // The phone's own saved settings: an old local style that must be ignored.
    settingsLoader: () async => device.copyWith(charsPerLine: 32, frame: FrameStyle.doubleAscii),
  ),
);

Future<List<Map<String, dynamic>>> prints(FirebaseFirestore db) async => [
  for (final d in (await db.collection('loading_bills').doc('s1_r1').collection('prints').orderBy('printNumber').get()).docs)
    d.data(),
];

Future<FakeFirebaseFirestore> roleDb(String role) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('me').set({'name': 'Me', 'role': role});
  return db;
}

Widget styleScreen(FirebaseFirestore db, {bool web = false, bool hasLocal = false, PrinterSettings dev = device, FakePrinter? printer}) =>
    MaterialApp(
      home: BillPrintStyleScreen(
        firestoreOverride: db,
        currentUidOverride: 'me',
        isWebOverride: web,
        printerOverride: printer ?? FakePrinter(),
        deviceSettingsLoader: () async => dev,
        hasLocalStyleOverride: () async => hasLocal,
      ),
    );

const styleKeys = [
  'printer-cpl', 'printer-spacing', 'printer-frame', 'printer-body-font', 'printer-double-strike',
  'printer-bold-body', 'printer-company-style', 'printer-company-spacing', 'printer-bold-headings',
  'printer-company-a-name', 'printer-company-b-phone',
];

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('model', () {
    test('missing doc / field = today\'s defaults; wrong types ignored', () async {
      final d = printStyleFromFields(null);
      expect(samePrintStyle(d, const PrinterSettings()), isTrue);
      final partial = printStyleFromFields({'frame': 'simpleAscii', 'charsPerLine': 'x', 'boldBody': 1});
      expect([partial.frame, partial.charsPerLine, partial.boldBody], [FrameStyle.simpleAscii, kDefaultCharsPerLine, false]);
      final st = await BillPrintStyleService(FakeFirebaseFirestore()).load(device: device);
      expect([st.version, st.exists, st.fromCache, st.settings.printerAddress], [0, false, false, 'AA:BB']);
      expect(samePrintStyle(st.settings, const PrinterSettings()), isTrue);
    });

    test('every style field round-trips with the same names as the local settings', () {
      const s = PrinterSettings(
        charsPerLine: 30, letterSpacing: 0, companyStyle: CompanyNameStyle.doubleHeight, companyLetterSpacing: 3,
        boldHeadings: true, bodyFont: BodyFont.b, doubleStrike: true, boldBody: true, frame: FrameStyle.boxGbk,
        companyAName: 'A CO', companyAPhone: '011', companyBName: 'B CO', companyBPhone: '022',
      );
      final m = printStyleFields(s);
      expect(m.keys.toSet(), {
        'charsPerLine', 'letterSpacing', 'companyStyle', 'companyLetterSpacing', 'boldHeadings', 'bodyFont',
        'doubleStrike', 'boldBody', 'frame', 'companyAName', 'companyAPhone', 'companyBName', 'companyBPhone',
      });
      expect(m['companyStyle'], 'doubleHeight');
      expect(m['frame'], 'boxGbk');
      expect(samePrintStyle(printStyleFromFields(m), s), isTrue);
    });

    test('save: settingsVersion +1 each time, who and when, all fields', () async {
      final db = FakeFirebaseFirestore();
      expect(await saveCentral(db, const PrinterSettings(frame: FrameStyle.simpleAscii)), 1);
      expect(await saveCentral(db, const PrinterSettings(charsPerLine: 30)), 2);
      final d = (await styleDoc(db))!;
      expect([d['settingsVersion'], d['updatedByUid'], d['updatedByName'], d['charsPerLine'], d['frame']],
          [2, 'adm', 'Admin', 30, 'none']); // the whole style is written each time
      expect(d['updatedAt'], isA<Timestamp>());
      final st = await BillPrintStyleService(db).load();
      expect([st.version, st.exists, st.settings.charsPerLine], [2, true, 30]);
    });

    test('offline: the last style this phone read is used; none -> defaults', () async {
      final online = FakeFirebaseFirestore();
      await saveCentral(online, const PrinterSettings(frame: FrameStyle.doubleAscii, charsPerLine: 30));
      final offline = OfflineStyleDb();
      final none = await BillPrintStyleService(offline).load(device: device);
      expect([none.fromCache, none.version, none.settings.frame], [true, 0, FrameStyle.none]);
      await BillPrintStyleService(online).load(); // caches
      final cached = await BillPrintStyleService(offline).load(device: device);
      expect([cached.fromCache, cached.version, cached.settings.frame, cached.settings.charsPerLine, cached.settings.printerAddress],
          [true, 1, FrameStyle.doubleAscii, 30, 'AA:BB']);
      expect(jsonDecode((await SharedPreferences.getInstance()).getString(kPrintStyleCacheKey)!)['settingsVersion'], 1);
    });

    test('central values change the bill lines and bytes', () {
      final bill = sampleBill();
      final plain = buildBillBytes(bill, printStyleFromFields(null));
      final styled = printStyleFromFields({'frame': 'simpleAscii', 'letterSpacing': 0, 'charsPerLine': 30});
      final framed = buildBillBytes(bill, styled);
      expect(ascii(framed), contains('+${'-' * 28}+'));
      expect(ascii(plain), isNot(contains('+-')));
      expect(billPrintLines(bill, styled).first.toString().length, 30);
    });

    test('roles that edit', () {
      expect(['admin', 'owner', 'management'].every(canEditBillPrintStyle), isTrue);
      expect(['supervisor', 'driver', null].any(canEditBillPrintStyle), isFalse);
    });

    test('hasLocalStyle: only when this phone saved settings before', () async {
      expect(await PrinterSettings.hasLocalStyle(), isFalse);
      await const PrinterSettings(frame: FrameStyle.simpleAscii).save();
      expect(await PrinterSettings.hasLocalStyle(), isTrue);
    });
  });

  group('Print Bill screen (supervisor)', () {
    testWidgets('no central doc: defaults (the phone\'s old local style is ignored); copy has settingsVersion 0', (t) async {
      final db = await seedLoad(FakeFirebaseFirestore());
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      final text = ascii(printer.sent.single.$2);
      expect(text, isNot(contains('==')));
      final c = (await prints(db)).single;
      expect([c['settingsVersion'], c['charsPerLine']], [0, kDefaultCharsPerLine]);
    });

    testWidgets('a saved change reaches the supervisor on the next print (read fresh at Print)', (t) async {
      final db = await seedLoad(FakeFirebaseFirestore());
      await saveCentral(db, const PrinterSettings(charsPerLine: 30));
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      // Admin saves while the supervisor's screen stays open.
      await saveCentral(db, const PrinterSettings(charsPerLine: 30, frame: FrameStyle.simpleAscii));
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(ascii(printer.sent.first.$2), isNot(contains('+-')));
      expect(ascii(printer.sent.last.$2), contains('+${'-' * 28}+'));
      final p = await prints(db);
      expect(p.map((c) => c['settingsVersion']), [1, 2]);
      expect(p.map((c) => c['charsPerLine']), [30, 30]);
      // The copy keeps the exact printed lines (framed in copy #2).
      expect(billLinesFromMaps(p[1]['lines']).first.toString(), '+${'-' * 28}+');
    });

    testWidgets('offline: prints with the cached central style', (t) async {
      final online = FakeFirebaseFirestore();
      await saveCentral(online, const PrinterSettings(frame: FrameStyle.doubleAscii));
      await BillPrintStyleService(online).load(); // cached on this phone
      final db = await seedLoad(OfflineStyleDb());
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(ascii(printer.sent.single.$2), contains('=' * 26));
      expect((await prints(db)).single['settingsVersion'], 1);
    });
  });

  group('screens', () {
    testWidgets('Printer setup (phone): printer + Test print only, no style controls', (t) async {
      final db = FakeFirebaseFirestore();
      await saveCentral(db, const PrinterSettings(frame: FrameStyle.simpleAscii));
      final printer = FakePrinter();
      await t.pumpWidget(MaterialApp(
        home: PrinterSetupScreen(
          printerOverride: printer, isWebOverride: false, settingsLoader: () async => device,
          settingsSaver: (_) async {}, firestoreOverride: db,
        ),
      ));
      await settle(t);
      for (final k in [...styleKeys, 'printer-calibration']) {
        expect(find.byKey(ValueKey(k)), findsNothing, reason: k);
      }
      expect(find.byKey(const ValueKey('printer-refresh')), findsOneWidget);
      await tapKey(t, 'printer-test');
      await settle(t);
      expect(ascii(printer.sent.single.$2), contains('+-')); // central frame in the sample bill
    });

    testWidgets('Bill print style: supervisors and others get no access', (t) async {
      for (final role in ['supervisor', 'driver']) {
        await t.pumpWidget(styleScreen(await roleDb(role)));
        await settle(t);
        expect(find.byKey(const ValueKey('style-no-access')), findsOneWidget);
        for (final k in styleKeys) {
          expect(find.byKey(ValueKey(k)), findsNothing);
        }
        await t.pumpWidget(const SizedBox());
      }
    });

    testWidgets('admin, owner, management: controls, live preview, Save with confirm (+1 version)', (t) async {
      await t.binding.setSurfaceSize(const Size(600, 2600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      for (final role in ['admin', 'owner', 'management']) {
        final db = await roleDb(role);
        await t.pumpWidget(styleScreen(db));
        await settle(t);
        for (final k in styleKeys) {
          expect(find.byKey(ValueKey(k)), findsOneWidget, reason: '$role $k');
        }
        expect(find.text('Not saved yet: every phone prints with the default style.'), findsOneWidget);
        expect(find.textContaining('+-'), findsNothing);
        await tapKey(t, 'printer-frame');
        await t.pumpAndSettle();
        await t.tap(find.text('Simple ASCII').last);
        await t.pumpAndSettle();
        expect(find.textContaining('+-'), findsWidgets); // live preview
        // Cancel: nothing written.
        await tapKey(t, 'style-save');
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('style-confirm-cancel')));
        await settle(t);
        expect(await styleDoc(db), isNull);
        await tapKey(t, 'style-save');
        await confirm(t);
        final d = (await styleDoc(db))!;
        expect([d['settingsVersion'], d['frame'], d['updatedByUid'], d['updatedByName']], [1, 'simpleAscii', 'me', 'Me']);
        expect(find.textContaining('Version 1'), findsWidgets);
        await t.pumpWidget(const SizedBox());
      }
    });

    testWidgets('Reset to defaults: editor only until Save', (t) async {
      await t.binding.setSurfaceSize(const Size(600, 2600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await roleDb('admin');
      await saveCentral(db, const PrinterSettings(frame: FrameStyle.doubleAscii, charsPerLine: 30));
      await t.pumpWidget(styleScreen(db));
      await settle(t);
      expect(find.textContaining('=' * 10), findsWidgets);
      await tapKey(t, 'style-reset');
      await confirm(t);
      expect(find.textContaining('=' * 10), findsNothing);
      expect((await styleDoc(db))!['frame'], 'doubleAscii');
      await tapKey(t, 'style-save');
      await confirm(t);
      final d = (await styleDoc(db))!;
      expect([d['frame'], d['charsPerLine'], d['settingsVersion']], ['none', kDefaultCharsPerLine, 2]);
    });

    testWidgets('unsaved edits can be test-printed (Android)', (t) async {
      await t.binding.setSurfaceSize(const Size(600, 2600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await roleDb('management');
      final printer = FakePrinter();
      await t.pumpWidget(styleScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'printer-frame');
      await t.pumpAndSettle();
      await t.tap(find.text('Double ASCII').last);
      await t.pumpAndSettle();
      await tapKey(t, 'style-sample-print');
      await settle(t);
      expect(printer.sent.single.$1, 'AA:BB');
      expect(ascii(printer.sent.single.$2), contains('=' * 26));
      expect(await styleDoc(db), isNull);
    });

    testWidgets('web: preview only, Save works', (t) async {
      await t.binding.setSurfaceSize(const Size(1200, 2600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await roleDb('admin');
      await t.pumpWidget(styleScreen(db, web: true));
      await settle(t);
      expect(find.byKey(const ValueKey('printer-test')), findsNothing);
      expect(find.byKey(const ValueKey('printer-calibration')), findsNothing);
      expect(find.byKey(const ValueKey('style-preview-only')), findsOneWidget);
      expect(find.byKey(const ValueKey('style-preview')), findsOneWidget);
      await tapKey(t, 'style-save');
      await confirm(t);
      expect((await styleDoc(db))!['settingsVersion'], 1);
    });

    testWidgets('first open, no central doc, local settings exist: offer + confirm', (t) async {
      await t.binding.setSurfaceSize(const Size(600, 2600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await roleDb('admin');
      final local = device.copyWith(frame: FrameStyle.simpleAscii, charsPerLine: 30, companyBName: 'LOCAL B LTD');
      await t.pumpWidget(styleScreen(db, hasLocal: true, dev: local));
      await settle(t);
      // Shown with the defaults until the offer is accepted (nothing written).
      expect(find.byKey(const ValueKey('style-offer-local')), findsOneWidget);
      expect(await styleDoc(db), isNull);
      await tapKey(t, 'style-use-local');
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('style-confirm-cancel')));
      await settle(t);
      expect(await styleDoc(db), isNull);
      await tapKey(t, 'style-use-local');
      await confirm(t);
      final d = (await styleDoc(db))!;
      expect([d['frame'], d['charsPerLine'], d['companyBName'], d['settingsVersion']], ['simpleAscii', 30, 'LOCAL B LTD', 1]);
      expect(d.containsKey('printerAddress'), isFalse); // the printer stays on the phone
      expect(find.byKey(const ValueKey('style-offer-local')), findsNothing);
    });

    testWidgets('no offer when the central doc exists or the phone has no local settings', (t) async {
      final db = await roleDb('admin');
      await t.pumpWidget(styleScreen(db));
      await settle(t);
      expect(find.byKey(const ValueKey('style-offer-local')), findsNothing);
      await saveCentral(db, const PrinterSettings());
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(styleScreen(db, hasLocal: true));
      await settle(t);
      expect(find.byKey(const ValueKey('style-offer-local')), findsNothing);
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        final db = await roleDb('admin');
        await t.pumpWidget(styleScreen(db, hasLocal: true));
        await settle(t);
        expect(t.takeException(), isNull);
        await tapKey(t, 'printer-frame');
        await t.pumpAndSettle();
        await t.tap(find.text('Box drawing (GBK, experimental)').last);
        await t.pumpAndSettle();
        await t.ensureVisible(find.byKey(const ValueKey('style-preview')));
        await t.pump();
        expect(t.takeException(), isNull);
        await t.pumpWidget(MaterialApp(
          home: PrinterSetupScreen(printerOverride: FakePrinter(), isWebOverride: false,
              settingsLoader: () async => device, firestoreOverride: db),
        ));
        await settle(t);
        expect(t.takeException(), isNull);
      });
    }
  });
}
