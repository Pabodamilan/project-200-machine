// Loading Bills: bill number search (all dates), PRINTED / NOT PRINTED
// chips, PNG download (copy as printed, PRINTED watermark, drafts), and the
// read-only Bill Number field for automatic numbers in the Edit dialogs.
import 'dart:io';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:project_200_machine/bill_png.dart';
import 'package:project_200_machine/loading_bill.dart';
import 'package:project_200_machine/loading_bills_screen.dart';
import 'package:project_200_machine/receipt_printer.dart';
import 'package:shared_preferences/shared_preferences.dart';

const kSettings = PrinterSettings(printerAddress: 'AA:BB', printerName: 'Qsprinter');

bool isPng(Uint8List b) =>
    b.length > 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 && b[4] == 0x0D && b[5] == 0x0A;

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

// Room for every row (the list builds lazily).
Future<void> tall(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1200, 2400));
  addTearDown(() => t.binding.setSurfaceSize(null));
}

Future<void> tapKey(WidgetTester t, String key) async {
  final f = find.byKey(ValueKey(key));
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
}

Map<String, dynamic> billData(String id, {required String number, required DateTime at, int printCount = 0, String supUid = 'sup1'}) => {
  'billNumber': number,
  'issuedAt': Timestamp.fromDate(at),
  'supervisorUid': supUid,
  'supervisorName': supUid == 'sup1' ? 'SUP ONE' : 'SUP TWO',
  'loadingSiteName': 'SITE A',
  'unloadingSiteName': 'KELANI YARD',
  'lorryNumber': 'LM-6435',
  'materialType': 'EX-SOIL',
  'hasMaterialType': true,
  'companyName': 'NODA CIVIMECH ENGINEERING (PVT) LTD',
  'companyPhone': '0112405727',
  'printCount': printCount,
  'recordRef': {'sessionId': 's1', 'recordId': id},
};

final copyLines = [
  const BillLine('LOADING DETAILS', align: kAlignCenter, bold: true),
  const BillLine('Bill No: 0001'),
];

// p1: printed twice (2 copies), u1: never printed, old: printed before
// copies were kept (no copy), far: printed, a year ago (outside 30 days),
// t2: another supervisor's bill.
Future<FakeFirebaseFirestore> db(String role, String uid) async {
  final d = FakeFirebaseFirestore();
  await d.collection('users').doc(uid).set({'name': 'Me', 'role': role});
  final bills = d.collection('loading_bills');
  await bills.doc('p1').set(billData('p1', number: '0001', at: DateTime(2026, 12, 23, 10), printCount: 2));
  for (final n in [1, 2]) {
    await bills.doc('p1').collection('prints').add({
      'printNumber': n,
      'printedAt': Timestamp.fromDate(DateTime(2026, 12, 23, 10 + n)),
      'printedByName': 'SUP ONE',
      'companyName': 'NODA CIVIMECH ENGINEERING (PVT) LTD',
      'via': 'bluetooth',
      'charsPerLine': 32,
      'lines': billLinesToMaps([...copyLines, if (n == 2) const BillLine('REPRINT 1')]),
    });
  }
  await bills.doc('u1').set(billData('u1', number: 'AB-77', at: DateTime(2026, 12, 24, 9)));
  await bills.doc('old').set(billData('old', number: '0005', at: DateTime(2026, 12, 20, 9), printCount: 1));
  await bills.doc('far').set(billData('far', number: '0003', at: DateTime(2025, 11, 2, 9), printCount: 1));
  await bills.doc('t2').set(billData('t2', number: 'XY-9', at: DateTime(2026, 12, 22, 9), supUid: 'sup2'));
  return d;
}

final saved = <(String, Uint8List)>[];
Future<bool> fakeSaver(String name, Uint8List bytes) async {
  saved.add((name, bytes));
  return true;
}

Widget list(FakeFirebaseFirestore d, String uid) => MaterialApp(
  home: LoadingBillsScreen(
    firestoreOverride: d,
    currentUidOverride: uid,
    isWebOverride: true,
    settingsLoader: () async => kSettings,
    nowOverride: DateTime(2026, 12, 27, 12),
    pngSaverOverride: fakeSaver,
  ),
);

Iterable<String> rowIds(WidgetTester t) => t
    .widgetList(find.byWidgetPredicate(
        (w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('loading-bills-row-')))
    .map((w) => '${(w.key as ValueKey).value}'.substring('loading-bills-row-'.length));

String chipText(WidgetTester t, String id) => (t.widget(find.descendant(
        of: find.byKey(ValueKey('loading-bills-status-$id')), matching: find.byType(Text))) as Text)
    .data!;

Future<LoadingBill> billOf(FakeFirebaseFirestore d, String id) async =>
    LoadingBill.fromMap(id, (await d.collection('loading_bills').doc(id).get()).data()!);

void main() {
  setUp(() {
    saved.clear();
    SharedPreferences.setMockInitialValues({});
  });

  group('search', () {
    test('contains, case-insensitive, 1 finds 0001', () {
      expect(billNumberMatches('0001', '1'), isTrue);
      expect(billNumberMatches('0001', '01'), isTrue);
      expect(billNumberMatches('1', '0001'), isTrue); // numbers compare as numbers
      expect(billNumberMatches('AB-77', 'b-7'), isTrue);
      expect(billNumberMatches('ab-77', 'AB'), isTrue);
      expect(billNumberMatches('0012', '2'), isTrue);
      expect(billNumberMatches('0010', '11'), isFalse);
      expect(billNumberMatches('AB-77', 'x'), isFalse);
      expect(billNumberMatches('anything', '  '), isTrue);
    });

    test('server lookup spellings: typed, case, plain and 4-digit number', () {
      expect(billNumberLookupCandidates('1').toSet(), {'1', '0001'});
      expect(billNumberLookupCandidates('0007').toSet(), {'0007', '7'});
      expect(billNumberLookupCandidates(' ab-7 ').toSet(), {'ab-7', 'AB-7'});
      expect(billNumberLookupCandidates(''), isEmpty);
      expect(billNumberLookupCandidates('x' * 40).length, lessThanOrEqualTo(10));
    });

    test('a typed number ignores the date range', () {
      final old = LoadingBill.fromMap('o', billData('o', number: '0003', at: DateTime(2025, 1, 1)));
      final f = LoadingBillsFilter(from: DateTime(2026, 12, 1), to: DateTime(2026, 12, 27));
      expect(filterLoadingBills([old], f), isEmpty);
      final g = LoadingBillsFilter(from: DateTime(2026, 12, 1), to: DateTime(2026, 12, 27), billNumber: '3');
      expect(filterLoadingBills([old], g).single.id, 'o');
    });

    testWidgets('every bill listed (printed or not) with its chip; the search bar is at the top', (t) async {
      final d = await db('admin', 'adm');
      await tall(t);
      await t.pumpWidget(list(d, 'adm'));
      await settle(t);
      expect(rowIds(t).toList(), ['u1', 'p1', 't2', 'old']); // 'far' is outside the 30 days
      expect(chipText(t, 'p1'), 'PRINTED x2');
      expect(chipText(t, 'old'), 'PRINTED x1');
      expect(chipText(t, 'u1'), 'NOT PRINTED');
      expect(chipText(t, 't2'), 'NOT PRINTED');
      expect(find.byKey(const ValueKey('loading-bills-show-unprinted')), findsNothing);
      // The search bar sits above the filters.
      expect(t.getTopLeft(find.byKey(const ValueKey('loading-bills-number'))).dy,
          lessThan(t.getTopLeft(find.byKey(const ValueKey('loading-bills-from'))).dy));
    });

    testWidgets('admin: a number finds bills on ANY date (printed and not printed)', (t) async {
      final d = await db('admin', 'adm');
      await d.collection('loading_bills').doc('farU').set(billData('farU', number: 'ZZ-500', at: DateTime(2024, 3, 1)));
      await tall(t);
      await t.pumpWidget(list(d, 'adm'));
      await settle(t);
      expect(rowIds(t), isNot(contains('far')));

      await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '3');
      await settle(t);
      expect(find.byKey(const ValueKey('loading-bills-all-dates')), findsOneWidget);
      expect(rowIds(t).toList(), ['far']); // 0003, a year ago: exact 4-digit lookup

      await t.enterText(find.byKey(const ValueKey('loading-bills-number')), 'zz');
      await settle(t);
      expect(rowIds(t).toList(), ['farU']); // not printed, 2024: prefix lookup
      expect(chipText(t, 'farU'), 'NOT PRINTED');

      await t.enterText(find.byKey(const ValueKey('loading-bills-number')), 'b-7');
      await settle(t);
      expect(rowIds(t).toList(), ['u1']); // contains, lower case, within the range

      await tapKey(t, 'loading-bills-number-clear');
      await settle(t);
      expect(rowIds(t).toList(), ['u1', 'p1', 't2', 'old']);
    });

    testWidgets('all-dates lookup waits 0.4 s after the last keystroke; Search looks up at once', (t) async {
      expect(kNumberSearchDebounce, const Duration(milliseconds: 400));
      final d = await db('admin', 'adm');
      await d.collection('loading_bills').doc('farU').set(billData('farU', number: 'ZZ-500', at: DateTime(2024, 3, 1)));
      await tall(t);
      await t.pumpWidget(list(d, 'adm'));
      await settle(t);
      final field = find.byKey(const ValueKey('loading-bills-number'));
      Future<void> wait(int ms) async {
        await t.pump(Duration(milliseconds: ms));
        await t.pump(); // let the lookup's futures finish
        await t.pump();
      }

      // 0003 is a year ago: only the server lookup finds it.
      await t.enterText(field, '3');
      await wait(300);
      expect(rowIds(t), isNot(contains('far')));
      await wait(150); // 450 ms after the keystroke
      expect(rowIds(t).toList(), ['far']);

      // Each keystroke restarts the wait.
      await t.enterText(field, 'z');
      await wait(300);
      await t.enterText(field, 'zz');
      await wait(300); // 600 ms after "z", 300 ms after "zz"
      expect(rowIds(t), isNot(contains('farU')));
      await wait(150);
      expect(rowIds(t).toList(), ['farU']);

      // The Search key looks up without waiting.
      await tapKey(t, 'loading-bills-number-clear');
      await settle(t);
      await t.enterText(field, '3');
      await t.testTextInput.receiveAction(TextInputAction.search);
      await wait(0);
      expect(rowIds(t).toList(), ['far']);
      await settle(t); // the cancelled timer leaves nothing pending
    });

    testWidgets('supervisor: own bills on any date, never others', (t) async {
      final d = await db('supervisor', 'sup1');
      await tall(t);
      await t.pumpWidget(list(d, 'sup1'));
      await settle(t);
      expect(rowIds(t), isNot(contains('t2')));
      await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '3');
      await settle(t);
      expect(rowIds(t).toList(), ['far']);
      await t.enterText(find.byKey(const ValueKey('loading-bills-number')), 'xy');
      await settle(t);
      expect(rowIds(t), isEmpty);
    });
  });

  group('PNG', () {
    test('renders a valid PNG, white paper, 58 mm look at 3x', () {
      final bytes = renderBillPng(copyLines, charsPerLine: 32);
      expect(isPng(bytes), isTrue);
      final im = img.decodePng(bytes)!;
      expect(im.width, (32 + 4) * 11 * 3);
      expect(im.height, greaterThan(100));
      final corner = im.getPixel(2, 2);
      expect([corner.r, corner.g, corner.b], [255, 255, 255]);
      // Some black ink was drawn.
      var dark = 0;
      for (final p in im) {
        if (p.r < 80) dark++;
      }
      expect(dark, greaterThan(100));
    });

    test('frame (GBK box), double size and right align render at the paper width', () {
      const s = PrinterSettings(frame: FrameStyle.boxGbk, charsPerLine: 32);
      final lines = applyFrame([
        const BillLine('NODA', bold: true, size: kSizeDoubleWidth | kSizeDoubleHeight, align: kAlignCenter),
        const BillLine('Bill No: 0001'),
      ], s);
      for (final l in lines) {
        expect(billLineColumns(l), 32); // box characters = 2 columns, as on paper
      }
      final bytes = renderBillPng([...lines, const BillLine('R', align: 2)], charsPerLine: 32);
      expect(isPng(bytes), isTrue);
      expect(img.decodePng(bytes)!.width, (32 + 4) * 11 * 3);
    });

    test('watermark only when asked; it changes the picture', () async {
      final bill = await billOf(await db('admin', 'adm'), 'u1');
      final lines = billPrintLines(bill.toPrintData(), kSettings);
      final plain = renderBillPng(lines, charsPerLine: kSettings.charsPerLine);
      final marked = renderBillPng(lines, charsPerLine: kSettings.charsPerLine, watermark: true);
      expect(isPng(marked), isTrue);
      expect(marked, isNot(equals(plain)));
      final a = img.decodePng(plain)!, b = img.decodePng(marked)!;
      expect([a.width, a.height], [b.width, b.height]);
      // Grey (not black, not white) pixels exist only with the watermark.
      int grey(img.Image im) => im.where((p) => p.r > 150 && p.r < 245 && p.r == p.g && p.g == p.b).length;
      expect(grey(b), greaterThan(grey(a) + 1000));
    });

    test('file names', () {
      expect(billPngFileName('0001', DateTime(2026, 12, 27, 18)), 'Bill_0001_2026-12-27.png');
      expect(billPngFileName('0001', DateTime(2026, 1, 5), draft: true), 'Bill_0001_2026-01-05_draft.png');
      expect(billPngFileName(' 12/ab ', DateTime(2026, 1, 5)), 'Bill_12-ab_2026-01-05.png');
      expect(billPngFileName('', null), 'Bill_NONUMBER_nodate.png');
    });

    test('source: printed copy / printed without copy / not printed', () async {
      final d = await db('admin', 'adm');
      final p1 = await billOf(d, 'p1');
      final copy = (await d.collection('loading_bills').doc('p1').collection('prints').where('printNumber', isEqualTo: 1).get())
          .docs.single.data();
      final a = billPngSource(p1, copy: copy, settings: kSettings);
      expect([a.watermark, a.rebuilt, a.charsPerLine, a.fileName], [true, false, 32, 'Bill_0001_2026-12-23.png']);
      expect(a.lines.map((l) => l.toString()), copyLines.map((l) => l.toString()));

      final old = await billOf(d, 'old');
      final b = billPngSource(old, settings: kSettings);
      expect([b.watermark, b.rebuilt, b.fileName], [true, true, 'Bill_0005_2026-12-20.png']);
      // As its latest print (printCount 1 -> "PRINT 1"), the printer's lines.
      expect(b.lines.map((l) => l.toString()),
          billPrintLines(old.copyWith(printCount: 0).toPrintData(), kSettings).map((l) => l.toString()));
      expect(b.lines.where((l) => l.text.startsWith('PRINT ')).map((l) => l.text), ['PRINT 1']);
      expect(b.lines.any((l) => l.text.contains('REPRINT')), isFalse);

      final u1 = await billOf(d, 'u1');
      final c = billPngSource(u1, settings: kSettings);
      expect([c.watermark, c.rebuilt, c.fileName], [false, true, 'Bill_AB-77_2026-12-24_draft.png']);
      expect(c.lines.map((l) => l.toString()), billPrintLines(u1.toPrintData(), kSettings).map((l) => l.toString()));
      expect(c.lines.any((l) => l.text.contains('AB-77')), isTrue);
      expect(c.lines.any((l) => l.text.contains('LM-6435')), isTrue);
      // A draft is the coming first print.
      expect(c.lines.where((l) => l.text.startsWith('PRINT ')).map((l) => l.text), ['PRINT 1']);
      expect(c.lines.any((l) => l.text.contains('REPRINT')), isFalse);
      expect(isPng(c.render()), isTrue);

      // Rebuilt, no copy, printed 3 times -> "PRINT 3" (n = printCount).
      final three = billPngSource(old.copyWith(printCount: 3), settings: kSettings);
      expect(three.lines.where((l) => l.text.startsWith('PRINT ')).map((l) => l.text), ['PRINT 3']);
    });

    testWidgets('row download: latest copy for a printed bill, draft for an unprinted one', (t) async {
      final d = await db('admin', 'adm');
      await tall(t);
      await t.pumpWidget(list(d, 'adm'));
      await settle(t);
      await tapKey(t, 'loading-bills-png-p1');
      await settle(t);
      expect(saved.single.$1, 'Bill_0001_2026-12-23.png');
      expect(isPng(saved.single.$2), isTrue);
      final copy2 = (await d.collection('loading_bills').doc('p1').collection('prints').where('printNumber', isEqualTo: 2).get())
          .docs.single.data();
      expect(saved.single.$2, billPngSource(await billOf(d, 'p1'), copy: copy2, settings: kSettings).render());
      expect(find.text('Saved Bill_0001_2026-12-23.png'), findsOneWidget);

      await tapKey(t, 'loading-bills-png-u1');
      await settle(t);
      expect(saved.last.$1, 'Bill_AB-77_2026-12-24_draft.png');
      expect(saved.last.$2, billPngSource(await billOf(d, 'u1'), settings: kSettings).render());

      await tapKey(t, 'loading-bills-png-old');
      await settle(t);
      expect(saved.last.$1, 'Bill_0005_2026-12-20.png');
      final oldWithMark = billPngSource(await billOf(d, 'old'), settings: kSettings);
      expect(oldWithMark.watermark, isTrue);
      expect(saved.last.$2, oldWithMark.render());
    });

    testWidgets('detail: watermark on printed bills only; pick an earlier print and download it', (t) async {
      final d = await db('admin', 'adm');
      await tall(t);
      await t.pumpWidget(list(d, 'adm'));
      await settle(t);
      await tapKey(t, 'loading-bills-row-p1');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-printed-watermark')), findsOneWidget);
      // Latest copy (#2), saved with the old wording: shown unedited.
      expect(find.text('REPRINT 1'), findsOneWidget);
      await tapKey(t, 'bill-detail-png');
      await settle(t);
      expect(saved.last.$1, 'Bill_0001_2026-12-23.png');
      final prints = await d.collection('loading_bills').doc('p1').collection('prints').get();
      Map<String, dynamic> copyN(int n) => prints.docs.firstWhere((p) => p['printNumber'] == n).data();
      final bill = await billOf(d, 'p1');
      expect(saved.last.$2, billPngSource(bill, copy: copyN(2), settings: kSettings).render());

      await t.dragUntilVisible(
          find.byKey(const ValueKey('bill-detail-print-1')), find.byType(ListView).last, const Offset(0, -200));
      await tapKey(t, 'bill-detail-print-1');
      await settle(t);
      await tapKey(t, 'bill-detail-png');
      await settle(t);
      expect(saved.last.$2, billPngSource(bill, copy: copyN(1), settings: kSettings).render());
      expect(saved.last.$2, isNot(equals(saved[saved.length - 2].$2)));
    });

    testWidgets('detail: unprinted bill = draft from the bill data, no watermark', (t) async {
      final d = await db('management', 'mgr');
      await tall(t);
      await t.pumpWidget(list(d, 'mgr'));
      await settle(t);
      await tapKey(t, 'loading-bills-row-u1');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-printed-watermark')), findsNothing);
      expect(find.byKey(const ValueKey('bill-detail-rebuilt')), findsOneWidget);
      expect(find.textContaining('Not printed yet'), findsOneWidget);
      await tapKey(t, 'bill-detail-png');
      await settle(t);
      expect(saved.single.$1, 'Bill_AB-77_2026-12-24_draft.png');
    });

    testWidgets('detail: old printed bill without a copy = rebuilt WITH the watermark', (t) async {
      final d = await db('owner', 'own');
      await tall(t);
      await t.pumpWidget(list(d, 'own'));
      await settle(t);
      await tapKey(t, 'loading-bills-row-old');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-detail-rebuilt')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-printed-watermark')), findsOneWidget);
      await tapKey(t, 'bill-detail-png');
      await settle(t);
      expect(saved.single.$1, 'Bill_0005_2026-12-20.png');
      expect(isPng(saved.single.$2), isTrue);
    });

    test('roles: admin/owner, management, supervisor (own list) download; nobody else', () {
      expect(canDownloadBillPng(loadingBillsViewerFor('admin')), isTrue);
      expect(canDownloadBillPng(loadingBillsViewerFor('owner')), isTrue);
      expect(canDownloadBillPng(loadingBillsViewerFor('management')), isTrue);
      expect(canDownloadBillPng(loadingBillsViewerFor('supervisor')), isTrue);
      expect(canDownloadBillPng(loadingBillsViewerFor('driver')), isFalse);
      expect(canDownloadBillPng(loadingBillsViewerFor(null)), isFalse);
    });

    testWidgets('supervisor: download buttons on own bills only', (t) async {
      final d = await db('supervisor', 'sup1');
      await tall(t);
      await t.pumpWidget(list(d, 'sup1'));
      await settle(t);
      expect(find.byKey(const ValueKey('loading-bills-png-p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('loading-bills-png-t2')), findsNothing);
    });

    testWidgets('the watermark never reaches the paper', (t) async {
      final d = await db('admin', 'adm');
      final p1 = await billOf(d, 'p1');
      final lines = billPrintLines(p1.toPrintData(), kSettings);
      expect(lines.any((l) => l.toString().contains('PRINTED')), isFalse);
      await t.pumpWidget(MaterialApp(home: Scaffold(body: BillPreview(lines: lines))));
      expect(find.byKey(const ValueKey('bill-printed-watermark')), findsNothing); // default off (Print Bill screen)
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('no overflow at ${size.width.toInt()} px (search, chips, download, detail)', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        final d = await db('admin', 'adm');
        await t.pumpWidget(list(d, 'adm'));
        await settle(t);
        expect(t.takeException(), isNull);
        await t.enterText(find.byKey(const ValueKey('loading-bills-number')), '0');
        await settle(t);
        expect(t.takeException(), isNull);
        await tapKey(t, 'loading-bills-row-p1');
        await settle(t);
        expect(t.takeException(), isNull);
        await t.pageBack();
        await t.pumpAndSettle();
        await tapKey(t, 'loading-bills-row-old');
        await settle(t);
        expect(t.takeException(), isNull);
      });
    }
  });

  group('Edit dialogs: automatic bill number is read-only', () {
    Future<FakeFirebaseFirestore> regDb({required String source, String billId = 's1_r1', String number = '0007'}) async {
      final d = FakeFirebaseFirestore();
      await d.collection('daily_sessions').doc('s1').collection('work_records').doc('r1').set({'billNumber': number});
      await d.collection('bill_numbers').doc(billNumberDocId(number)).set({'billId': billId, 'source': source});
      return d;
    }

    DocumentReference rec(FakeFirebaseFirestore d) =>
        d.collection('daily_sessions').doc('s1').collection('work_records').doc('r1');

    test('isAutoReservedBillNumber', () async {
      Future<bool> check(FakeFirebaseFirestore d, [String n = '0007']) =>
          isAutoReservedBillNumber(d, billNumber: n, sessionId: 's1', recordId: 'r1');
      expect(await check(await regDb(source: 'auto')), isTrue);
      expect(await check(await regDb(source: 'entered')), isFalse); // typed
      expect(await check(await regDb(source: 'record')), isFalse); // typed on the load
      expect(await check(await regDb(source: 'auto', billId: 's9_r9')), isFalse); // another load's number
      expect(await check(FakeFirebaseFirestore()), isFalse); // no registry doc (old load)
      expect(await check(await regDb(source: 'auto'), ''), isFalse);
    });

    Widget field(DocumentReference ref, TextEditingController c) =>
        MaterialApp(home: Scaffold(body: BillNumberEditField(controller: c, ref: ref)));

    TextField tf(WidgetTester t) => t.widget(find.byKey(const ValueKey('edit-bill-number')));

    testWidgets('auto load: locked, lock icon, "Automatic number"', (t) async {
      final d = await regDb(source: 'auto');
      final c = TextEditingController(text: '0007');
      await t.pumpWidget(field(rec(d), c));
      await settle(t);
      expect(tf(t).readOnly, isTrue);
      expect(find.byKey(const ValueKey('edit-bill-number-lock')), findsOneWidget);
      expect(find.text('Automatic number'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('edit-bill-number')), '9999');
      expect(c.text, '0007');
    });

    testWidgets('typed load: editable', (t) async {
      final d = await regDb(source: 'entered', number: '4711');
      final c = TextEditingController(text: '4711');
      await t.pumpWidget(field(rec(d), c));
      await settle(t);
      expect(tf(t).readOnly, isFalse);
      expect(find.byKey(const ValueKey('edit-bill-number-lock')), findsNothing);
      expect(find.text('Automatic number'), findsNothing);
      await t.enterText(find.byKey(const ValueKey('edit-bill-number')), '4712');
      expect(c.text, '4712');
    });

    testWidgets('no registry doc, empty number, manual site report: editable', (t) async {
      final d = FakeFirebaseFirestore();
      for (final (ref, text) in [
        (rec(d), '0007'),
        (rec(d), ''),
        (d.collection('manual_site_reports').doc('m1') as DocumentReference, '0007'),
      ]) {
        final c = TextEditingController(text: text);
        await t.pumpWidget(field(ref, c));
        await settle(t);
        expect(tf(t).readOnly, isFalse);
        await t.pumpWidget(const SizedBox());
      }
    });

    test('used by the Transport Record, Driver Salary, Transport Summary and Site Reports Edit dialogs', () {
      final src = File('lib/main.dart').readAsStringSync();
      expect('BillNumberEditField(controller: billNumberController, ref: ref)'.allMatches(src).length, 4);
    });
  });
}
