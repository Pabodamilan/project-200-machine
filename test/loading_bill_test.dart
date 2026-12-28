// Loading Bill printing: pure ESC/POS bytes (company name styles, test
// print), bill save / typed bill number / reprint, web (no Bluetooth) path,
// and layout at 360/390/1200 px. No digital signatures, no counters.
import 'dart:typed_data';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:project_200_machine/bill_print_style.dart';
import 'package:project_200_machine/bill_print_style_screen.dart';
import 'package:project_200_machine/loading_bill.dart';
import 'package:cloud_firestore/cloud_firestore.dart' show FieldValue, Timestamp;
import 'package:project_200_machine/main.dart'
    show ManagementSiteReportsScreen, NewWorkDialog, ReferenceCollectionCache, kLoadingCategories, kOtherCategories,
        loadNewWorkLoadingTypes;
import 'package:project_200_machine/receipt_printer.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ------------------------------------------------------------ byte parser

class PChar {
  final String ch;
  final bool bold;
  final int size;
  final int spacing;
  final bool gbk; // a double-byte GBK character (2 columns)
  const PChar(this.ch, this.bold, this.size, this.spacing, this.gbk);
  int get columns => (gbk ? 2 : 1) * (size & 0x10 != 0 ? 2 : 1);
  double get dots => columns * (kCharCellDots + spacing);
}

class PLine {
  final List<PChar> chars;
  final bool _bold;
  final int _size;
  final int align;
  final int spacing;
  final int font; // ESC M n
  final bool strike; // ESC G n
  final bool chinese; // FS & active at the line feed
  PLine(this.chars, this._bold, this._size, this.align, this.spacing, this.font, this.strike, this.chinese);
  String get text => chars.map((c) => c.ch).join();
  // Line attributes: of its characters (framed lines: the text inside the
  // borders; borders are always normal), else the state at the line feed.
  bool get bold => chars.isEmpty ? _bold : chars.any((c) => c.bold);
  int get size => chars.isEmpty ? _size : chars.fold<int>(0, (a, c) => c.size != 0 ? c.size : a);
  int get columns => chars.fold<int>(0, (a, c) => a + c.columns);
  // Printed width in dots (character + its ESC SP gap; double width x2).
  double get dots => chars.fold<double>(0, (a, c) => a + c.dots);
  // Every character at one spacing (frame borders line up).
  bool get oneSpacing => chars.every((c) => c.spacing == spacing);
  @override
  String toString() => text;
}

// Text inside a frame border ("| x |", "|| x ||", "│ x │"), untrimmed.
String inner(PLine l) {
  final m = RegExp(r'^(\|\||\||│) (.*) (\|\||\||│)$').firstMatch(l.text);
  return m == null ? l.text : m.group(2)!;
}

class Parsed {
  final List<PLine> lines = [];
  final List<int> textBytes = [];
  final List<int> sizesSet = [];
}

final Map<String, String> _gbkToBox = {
  for (final e in kGbkBoxBytes.entries) '${e.value[0]},${e.value[1]}': e.key,
};

// Fails on any command it doesn't know (so e.g. ESC * bit images can't
// sneak back in).
Parsed parse(Uint8List b) {
  final p = Parsed();
  var bold = false, size = 0, align = 0, spacing = 0, font = 0;
  var strike = false, chinese = false;
  final cur = <PChar>[];
  var i = 0;
  while (i < b.length) {
    final c = b[i];
    if (c == 0x1B) {
      final cmd = b[i + 1];
      switch (cmd) {
        case 0x40:
          i += 2;
        case 0x61:
          align = b[i + 2];
          i += 3;
        case 0x45:
          bold = b[i + 2] == 1;
          i += 3;
        case 0x20:
          spacing = b[i + 2];
          i += 3;
        case 0x4D:
          font = b[i + 2];
          i += 3;
        case 0x47:
          strike = b[i + 2] == 1;
          i += 3;
        case 0x64:
          i += 3;
        default:
          fail('unexpected ESC ${cmd.toRadixString(16)} at $i');
      }
    } else if (c == 0x1C) {
      final cmd = b[i + 1];
      switch (cmd) {
        case 0x26:
          chinese = true;
          i += 2;
        case 0x2E:
          chinese = false;
          i += 2;
        case 0x53:
          i += 4;
        default:
          fail('unexpected FS ${cmd.toRadixString(16)} at $i');
      }
    } else if (c == 0x1D) {
      expect(b[i + 1], 0x21);
      size = b[i + 2];
      p.sizesSet.add(size);
      i += 3;
    } else if (c == 0x0A) {
      p.lines.add(PLine([...cur], bold, size, align, spacing, font, strike, chinese));
      cur.clear();
      i++;
    } else if (c >= 0x80) {
      expect(chinese, isTrue, reason: 'GBK byte outside Chinese mode at $i');
      final box = _gbkToBox['$c,${b[i + 1]}'];
      expect(box, isNotNull, reason: 'unknown GBK code at $i');
      cur.add(PChar(box!, bold, size, spacing, true));
      i += 2;
    } else {
      cur.add(PChar(String.fromCharCode(c), bold, size, spacing, false));
      p.textBytes.add(c);
      i++;
    }
  }
  return p;
}

// ------------------------------------------------------------ fixtures

const kNoda = 'NODA CIVIMECH ENGINEERING (PVT) LTD';
const kCeylon = 'CEYLON MINERAL CORPORATION (PVT) LTD';

BillPrintData longBill({int printCount = 0, String company = kNoda, String phone = '0112405727'}) => BillPrintData(
  companyName: company,
  companyPhone: phone,
  billNumber: '000123-EXTRA-LONG-BILL-NUMBER-VALUE',
  issuedAt: DateTime(2026, 12, 22, 14, 5),
  lorryNumber: 'WP LM-6435 VERY LONG LORRY NUMBER PLATE TEXT',
  materialType: 'EX-SOIL MIXED WITH GRAVEL AND CRUSHED ROCK FROM CUTTING',
  loadingSiteName: 'KOTTAWA EXPRESSWAY INTERCHANGE SOUTHERN QUARRY LOADING AREA NUMBER 2',
  unloadingSiteName: 'SUPERCALIFRAGILISTICEXPIALIDOCIOUSYARDNAMEWITHOUTSPACES COLOMBO',
  supervisorName: 'WIJESINGHE MUDIYANSELAGE KASUN CHATHURANGA PERERA',
  printCount: printCount,
);

class FakePrinter implements ReceiptPrinter {
  bool supported = true;
  PrinterException? failWith;
  final sent = <(String, Uint8List)>[];
  @override
  bool get isSupported => supported;
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<List<PrinterDevice>> pairedDevices() async => const [
    PrinterDevice('Qsprinter', 'AA:BB:CC:DD:EE:FF'),
  ];
  @override
  Future<void> printBytes(String address, Uint8List bytes) async {
    if (failWith != null) throw failWith!;
    sent.add((address, bytes));
  }
}

const settingsWithPrinter = PrinterSettings(
  printerAddress: 'AA:BB:CC:DD:EE:FF',
  printerName: 'Qsprinter',
);

// Central print style (settings/loadingBillPrint): saved as an admin would.
Future<int> saveCentralStyle(FakeFirebaseFirestore db, PrinterSettings s) =>
    BillPrintStyleService(db).save(s, uid: 'adm', name: 'Admin');

Future<PrinterSettings> centralStyle(FakeFirebaseFirestore db) async =>
    printStyleFromFields((await db.collection('settings').doc('loadingBillPrint').get()).data());

// "Bill print style" (admin), this phone's printer = settingsWithPrinter.
Future<FakeFirebaseFirestore> styleDb({String role = 'admin'}) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc('adm').set({'name': 'Admin', 'role': role});
  return db;
}

Widget styleScreen(FakeFirebaseFirestore db, {FakePrinter? printer, PrinterSettings device = settingsWithPrinter}) =>
    MaterialApp(
      home: BillPrintStyleScreen(
        firestoreOverride: db,
        currentUidOverride: 'adm',
        isWebOverride: false,
        printerOverride: printer ?? FakePrinter(),
        deviceSettingsLoader: () async => device,
        hasLocalStyleOverride: () async => false,
      ),
    );

// Save + confirm on "Bill print style".
Future<void> saveStyle(WidgetTester t) async {
  final f = find.byKey(const ValueKey('style-save'));
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
  await t.pumpAndSettle();
  if (find.byKey(const ValueKey('style-confirm-ok')).evaluate().isNotEmpty) {
    await t.tap(find.byKey(const ValueKey('style-confirm-ok')));
  }
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Map<String, dynamic> record({String bill = '4711'}) => {
  'isLoadingCategory': true,
  'truckNumber': 'LM-6435',
  'billNumber': bill,
  'category': 'EX-SOIL',
  'unloadingSiteName': 'KELANI YARD',
  'unloadingSiteId': 'u1',
};

Future<FakeFirebaseFirestore> seed({
  String viewerRole = 'supervisor',
  String viewerUid = 'sup1',
  String bill = '4711',
}) async {
  final db = FakeFirebaseFirestore();
  await db.collection('users').doc(viewerUid).set({'name': 'Viewer', 'role': viewerRole});
  await db.collection('daily_sessions').doc('s1').set({'supervisorUid': 'sup1', 'date': '2026-12-22'});
  await db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1').set(record(bill: bill));
  return db;
}

// The work_records doc exactly as WorkSessionScreen._startNewWork writes it
// (lib/main.dart, batch.set(newRef, {...})), for each way a supervisor
// starts a load:
//  - "+ NEW WORK" dialog: "Loading" -> Loading Type from the site's
//    Availability list (e.g. 'Mud'), always isLoadingCategory true;
//    "Other work" -> Work Category from kOtherCategories, never a load.
//    Old loads may still carry 'Soil Loading' etc.
//  - QR scan: a category from the site's availableCategories
//    (e.g. 'EX-SOIL'), always isLoadingCategory true.
Map<String, dynamic> startedLoad({
  required String category,
  required bool viaQr,
  String loadType = 'company',
  String truck = 'LK-6085',
  String bill = '4711',
}) {
  final isPrivate = loadType == 'private';
  final now = Timestamp.fromDate(DateTime(2026, 12, 22, 8, 30));
  return {
    'category': category,
    'isLoadingCategory': viaQr ? true : !kOtherCategories.contains(category),
    'status': isPrivate ? 'paused' : 'running',
    'totalDurationSeconds': 0,
    'lastResumedAt': isPrivate ? null : now,
    'truckNumber': truck,
    'billNumber': bill,
    'unloadingSiteName': 'KELANI YARD',
    'unloadingSiteId': 'u1',
    'distanceKm': 12.0,
    'startMeter': null,
    'endMeter': null,
    'truckDriverName': 'DRIVER',
    'cubeCount': '10',
    'machineOperatorName': 'OP',
    'loadType': loadType,
    if (viaQr && !isPrivate) 'autoCompleteViaGps': true,
    'loadStartedAt': now,
    'loadCompletedAt': isPrivate ? now : null,
    'isCompleted': isPrivate,
    if (isPrivate) 'isVerified': true,
    'createdAt': now,
    'date': '2026-12-22',
    'machineName': 'EX-01',
    'siteName': 'SITE A',
    'supervisorName': 'SUP ONE',
  };
}

Future<FakeFirebaseFirestore> seedLoad(Map<String, dynamic> load) async {
  final db = await seed();
  await db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1').set(load);
  return db;
}

Widget billScreen(
  FakeFirebaseFirestore db, {
  String uid = 'sup1',
  FakePrinter? printer,
  bool web = false,
  Map<String, dynamic>? rec,
  PrinterSettings settings = settingsWithPrinter,
}) => MaterialApp(
  home: LoadingBillScreen(
    sessionId: 's1',
    recordId: 'r1',
    record: rec ?? record(),
    loadingSiteId: 'site1',
    loadingSiteName: 'SITE A',
    supervisorName: 'SUP ONE',
    firestoreOverride: db,
    currentUidOverride: uid,
    isWebOverride: web,
    printerOverride: printer ?? FakePrinter(),
    settingsLoader: () async => settings,
  ),
);

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> tapKey(WidgetTester t, String key) async {
  final f = find.byKey(ValueKey(key));
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
}

Future<Map<String, dynamic>?> billDoc(FakeFirebaseFirestore db, [String id = 's1_r1']) async =>
    (await db.collection('loading_bills').doc(id).get()).data();

Future<Map<String, dynamic>> workRecord(FakeFirebaseFirestore db) async =>
    (await db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1').get()).data()!;

Future<LoadingBill> issue(
  FakeFirebaseFirestore db, {
  String recordId = 'r1',
  String number = '4711',
  Map<String, dynamic>? rec,
}) => LoadingBillService(db).issue(
  sessionId: 's1', recordId: recordId, record: rec ?? record(), billNumber: number,
  loadingSiteId: 'site1', loadingSiteName: 'SITE A',
  supervisorUid: 'sup1', supervisorName: 'SUP ONE',
  companyName: 'NODA CIVIMECH ENGINEERING', createdByUid: 'sup1',
);

const kExpectedBillFields = {
  'billNumber', 'billNumberSource', 'billYear', 'recordRef', 'companyName', 'companyPhone', 'issuedAt',
  'lorryNumber', 'materialType', 'loadingSiteId', 'loadingSiteName', 'unloadingSiteId', 'unloadingSiteName',
  'supervisorUid', 'supervisorName', 'printCount', 'createdByUid',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async => Firebase.initializeApp());
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    webPrintOverride = null;
    ReferenceCollectionCache.reset();
  });

  group('buildBillBytes', () {
    for (final cpl in [24, 26, 28, 32]) {
      for (final style in CompanyNameStyle.values) {
        test('every line fits $cpl chars (${style.name}) at every spacing, long values', () {
          for (var ls = 0; ls <= 2; ls++) {
            for (var cs = 1; cs <= 4; cs++) {
              for (final bh in [false, true]) {
                for (final frame in FrameStyle.values) {
                  final s = PrinterSettings(
                    charsPerLine: cpl, letterSpacing: ls, companyStyle: style,
                    companyLetterSpacing: cs, boldHeadings: bh, frame: frame,
                  );
                  // The chosen characters per line is kept even when it is
                  // more than the measured paper holds (32 at spacing 2).
                  final physical = cpl * (kCharCellDots + ls) <= kPrintableWidthDots;
                  for (final company in [kNoda, kCeylon]) {
                    for (final bytes in [
                      buildBillBytes(longBill(printCount: 3, company: company), s),
                      if (cs == 2 && company == kNoda) buildTestPrintBytes(s, company: BillCompany(company, '0112405727')),
                    ]) {
                      for (final l in parse(bytes).lines) {
                        final why = '"${l.text}" cpl=$cpl ls=$ls cs=$cs ${style.name} ${frame.name}';
                        if (l.chars.any((c) => c.ch == '|' || c.ch == '│' || c.ch == '+' || c.ch == '=' || c.gbk)) {
                          // Framed: the whole line at the body spacing,
                          // exactly the frame width.
                          expect(l.oneSpacing, isTrue, reason: why);
                          expect(l.columns, lessThanOrEqualTo(cpl), reason: why);
                          if (physical) expect(l.dots, lessThanOrEqualTo(kPrintableWidthDots), reason: why);
                        } else {
                          expect(l.text.length, lessThanOrEqualTo(cpl), reason: why);
                          if (l.size != 0 || l.spacing != ls || physical) {
                            // Company name (any style) and bold headings
                            // always fit the measured width; body lines fit
                            // whenever the chosen cpl does.
                            expect(l.dots, lessThanOrEqualTo(paperWidthDots(s)), reason: why);
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
          final s = PrinterSettings(charsPerLine: cpl, companyStyle: style);
          final p = parse(buildBillBytes(longBill(printCount: 3), s));
          for (final l in p.lines.where((l) => l.size == 0 && l.spacing == s.letterSpacing)) {
            expect(l.text.length, lessThanOrEqualTo(cpl), reason: '"${l.text}"');
          }
          final i = p.lines.indexWhere((l) => l.text == 'LOADING SITE:');
          expect(p.lines[i + 1].text, startsWith(' K'));
          expect(p.lines[i + 2].text, startsWith(' '));
        });
      }
    }

    test('ASCII only: non-ASCII becomes ?', () {
      final bill = BillPrintData(
        billNumber: '12',
        issuedAt: DateTime(2026),
        lorryNumber: 'ශ්‍රී-12',
        loadingSiteName: 'கொழும்பு',
        unloadingSiteName: 'Café ✓',
        supervisorName: 'කසුන්',
      );
      final p = parse(buildBillBytes(bill, const PrinterSettings()));
      expect(p.textBytes.every((c) => c >= 0x20 && c <= 0x7E), isTrue);
      expect(p.lines.any((l) => l.text.contains('Caf? ?')), isTrue);
      expect(asciiOnly('a\tb\nc'), 'a b c');
    });

    test('default company name: bold, normal size, centered, spacing 2, split to fit; TEL line; no GS ! size', () {
      const s = PrinterSettings(letterSpacing: 0);
      final b = buildBillBytes(longBill(), s);
      // ESC @, ESC M 0 (Font A), ESC G 0 (no double strike), ESC SP 0
      expect(b.sublist(0, 11), [0x1B, 0x40, 0x1B, 0x4D, 0, 0x1B, 0x47, 0, 0x1B, 0x20, 0]);
      final p = parse(b);
      // 26 chars at spacing 0 = 169 dots; company spacing 2 -> 19 fit.
      expect(p.lines.take(5).map((l) => l.text), ['NODA CIVIMECH', 'ENGINEERING', '(PVT) LTD', 'TEL: 0112405727', '-' * 26]);
      for (final l in p.lines.take(3)) {
        expect([l.bold, l.size, l.align, l.spacing], [true, 0, 1, 2]);
      }
      expect([p.lines[3].bold, p.lines[3].align, p.lines[3].spacing], [false, 1, 0]);
      // Rest of the bill back on the letterSpacing setting.
      expect(p.lines.skip(3).every((l) => l.spacing == 0), isTrue);
      expect(p.sizesSet, [0]); // only the end-of-bill reset
      expect(PrinterSettings().companyStyle, CompanyNameStyle.bold);
      expect(PrinterSettings().companyLetterSpacing, 2);
      expect(PrinterSettings().boldHeadings, isFalse);
    });

    test('company letter spacing 1..4 applies only to the company lines', () {
      for (var cs = 1; cs <= 4; cs++) {
        final p = parse(buildBillBytes(longBill(), PrinterSettings(companyLetterSpacing: cs)));
        expect(p.lines.take(2).map((l) => l.spacing), [cs, cs], reason: '$cs');
        expect(p.lines.take(2).map((l) => l.text), ['NODA CIVIMECH', 'ENGINEERING (PVT) LTD']);
        expect(p.lines.skip(2).every((l) => l.spacing == kDefaultLetterSpacing), isTrue);
      }
      expect(PrinterSettings(companyLetterSpacing: 0).companyLetterSpacing, 1);
      expect(PrinterSettings(companyLetterSpacing: 9).companyLetterSpacing, 4);
    });

    test('company spacing is clamped so NODA CIVIMECH stays on one line', () {
      // Measured width model: cell 6.5 dots + spacing, paper 240 dots.
      // Default 26 chars at spacing 2 = 26 * 8.5 = 221 dots; at company
      // spacing 4 a character takes 10.5 dots -> 21 fit, so 4 is kept.
      expect(kCharCellDots, 6.5);
      expect(kPrintableWidthDots, 240);
      expect(paperWidthDots(const PrinterSettings()), 221);
      expect(paperWidthDots(const PrinterSettings(charsPerLine: 28, letterSpacing: 1)), 210);
      expect(paperWidthDots(const PrinterSettings(charsPerLine: 32, letterSpacing: 2)), 240); // capped
      expect(lineWidthDots(10, 2), 85);
      expect(lineWidthDots(10, 2, doubleWidth: true), 170); // cell AND gap doubled
      expect(charsThatFit(const PrinterSettings(), 1), 29); // 221 / 7.5
      expect(effectiveCompanySpacing(const PrinterSettings(companyLetterSpacing: 4), kNoda), 4);
      // Spacing is lowered only until the longest WORD fits: double width
      // at 26/2, ENGINEERING (11) needs 11*2*(6.5+n) <= 221 -> n <= 3.
      const dw = PrinterSettings(companyStyle: CompanyNameStyle.doubleWidth, companyLetterSpacing: 4);
      expect(effectiveCompanySpacing(dw, kNoda), 3);
      final p = parse(buildBillBytes(longBill(), dw));
      expect(p.lines.take(4).map((l) => l.text), ['NODA', 'CIVIMECH', 'ENGINEERING', '(PVT) LTD']);
      expect(p.lines.take(4).every((l) => l.spacing == 3 && l.size == 0x10), isTrue);
      // A word that can't fit even at spacing 1 is hard-split.
      const narrow = PrinterSettings(charsPerLine: 24, letterSpacing: 0, companyLetterSpacing: 4);
      const longWord = 'NODACIVIMECHENGINEERINGCO LTD'; // 25-char word
      expect(effectiveCompanySpacing(narrow, longWord), 1);
      final lines = companyNameLines(longWord, narrow, CompanyNameStyle.bold);
      expect(lines.length, greaterThan(1));
      for (final l in lines) {
        expect(lineWidthDots(l.text.length, l.charSpacing!), lessThanOrEqualTo(paperWidthDots(narrow)));
      }
      // Double width falls back to normal width when a word can't fit.
      final dwNarrow = companyNameLines(kCeylon, const PrinterSettings(charsPerLine: 24, letterSpacing: 0, companyStyle: CompanyNameStyle.doubleWidth), CompanyNameStyle.doubleWidth);
      for (final l in dwNarrow) {
        expect(lineWidthDots(l.text.length, l.charSpacing!, doubleWidth: l.doubleWidth), lessThanOrEqualTo(156));
      }
    });

    test('bold headings: OFF = normal; ON = bold with spacing 1', () {
      for (final on in [false, true]) {
        final p = parse(buildBillBytes(longBill(), PrinterSettings(boldHeadings: on)));
        for (final h in kBillHeadings) {
          final l = p.lines.firstWhere((l) => l.text == h, orElse: () => fail('$h missing'));
          expect([l.bold, l.spacing], on ? [true, 1] : [false, 2], reason: '$h on=$on');
        }
        // Values / other lines unaffected.
        final v = p.lines.firstWhere((l) => l.text.startsWith(' K'));
        expect([v.bold, v.spacing], [false, 2]);
        expect(p.lines.firstWhere((l) => l.text == 'LOADING DETAILS').bold, isTrue);
      }
    });

    test('double width / double height apply only to the company lines', () {
      for (final (style, size) in [(CompanyNameStyle.doubleWidth, 0x10), (CompanyNameStyle.doubleHeight, 0x01)]) {
        final p = parse(buildBillBytes(longBill(), PrinterSettings(companyStyle: style)));
        final sized = p.lines.where((l) => l.size != 0).toList();
        expect(
          sized.map((l) => l.text),
          style == CompanyNameStyle.doubleWidth
              ? ['NODA CIVIMECH', 'ENGINEERING', '(PVT) LTD']
              : ['NODA CIVIMECH', 'ENGINEERING (PVT) LTD'],
          reason: style.name,
        );
        expect(p.lines[sized.length].text, 'TEL: 0112405727');
        expect(p.lines[sized.length].size, 0);
        final sp = effectiveCompanySpacing(PrinterSettings(companyStyle: style), kNoda);
        expect(sized.every((l) => l.size == size && l.bold && l.align == 1 && l.spacing == sp), isTrue);
        expect(p.sizesSet, [size, 0, 0]); // back to normal + end reset
      }
    });

    test('layout: alignment, dashed width, section order, RECEIVED BY block', () {
      final p = parse(buildBillBytes(longBill(), const PrinterSettings()));
      final title = p.lines.firstWhere((l) => l.text == 'LOADING DETAILS');
      expect(title.align == 1 && title.bold, isTrue);
      expect(p.lines.firstWhere((l) => l.text.startsWith('Date')).text, 'Date: 2026-12-22 14:05');
      expect(p.lines.last.text, 'Thank you');
      expect(p.lines.last.align, 1);
      final dashes = p.lines.where((l) => l.text.startsWith('-')).toList();
      expect(dashes.length, 5);
      expect(dashes.every((l) => l.text == '-' * 26), isTrue);
      final order = ['LOADING DETAILS', 'Bill No', 'Date', 'Lorry', 'Type', 'LOADING SITE:', 'UNLOADING SITE:', 'SUPERVISOR:', 'RECEIVED BY', 'Thank you'];
      var last = -1;
      for (final o in order) {
        final i = p.lines.indexWhere((l) => l.text.startsWith(o));
        expect(i, greaterThan(last), reason: o);
        last = i;
      }
      // Supervisor signs on paper: dotted line right after the name.
      final sup = p.lines.indexWhere((l) => l.text == 'SUPERVISOR:');
      final supSign = p.lines.indexWhere((l) => l.text == 'Sign: ${'.' * 20}');
      expect(supSign, greaterThan(sup));
      // Handwriting block, one line header at 26.
      final r = p.lines.indexWhere((l) => l.text.startsWith('RECEIVED BY'));
      expect(p.lines.sublist(r, r + 7).map((l) => l.text), [
        'RECEIVED BY (UNLOADING):',
        '',
        'Name: ${'.' * 20}',
        '',
        'Sign: ${'.' * 20}',
        '',
        '-' * 26,
      ]);
      expect(p.lines[r].bold, isFalse); // Bold headings default OFF
      expect(p.lines.sublist(r).where((l) => l.text.contains('KELANI') || l.text.contains('COLOMBO')), isEmpty);
    });

    test('Type line: right after Lorry, exact value, fits 24/28/32', () {
      BillPrintData bill(String type) => BillPrintData(
        billNumber: '1', issuedAt: DateTime(2026), lorryNumber: 'LM-6435', materialType: type,
        loadingSiteName: 'A', unloadingSiteName: 'B', supervisorName: 'C',
      );
      for (final cpl in [24, 28, 32]) {
        final s = PrinterSettings(charsPerLine: cpl);
        final p = parse(buildBillBytes(bill('EX-SOIL'), s));
        final lorry = p.lines.indexWhere((l) => l.text == 'Lorry: LM-6435');
        expect(p.lines[lorry + 1].text, 'Type: EX-SOIL');
        expect([p.lines[lorry + 1].bold, p.lines[lorry + 1].align], [false, 0]);
        // Long value: label line + 1-space indented wrapped value, all within cpl.
        final long = parse(buildBillBytes(bill('EX-SOIL MIXED WITH GRAVEL AND CRUSHED ROCK FROM CUTTING'), s));
        final i = long.lines.indexWhere((l) => l.text.startsWith('Type'));
        expect(long.lines[i].text, 'Type:');
        expect(long.lines[i + 1].text, startsWith(' EX-SOIL'));
        final valueLines = long.lines.skip(i + 1).takeWhile((l) => l.text.startsWith(' '));
        expect(valueLines.map((l) => l.text.trim()).join(' '), 'EX-SOIL MIXED WITH GRAVEL AND CRUSHED ROCK FROM CUTTING');
        for (final l in long.lines) {
          expect(l.text.length, lessThanOrEqualTo(cpl), reason: '"${l.text}"');
        }
      }
      // ASCII rule applies.
      expect(parse(buildBillBytes(bill('පස EX'), const PrinterSettings())).lines.any((l) => l.text == 'Type: ?? EX'), isTrue);
    });

    test('Type line omitted when the load has no type', () {
      for (final empty in ['', '   ']) {
        final p = parse(buildBillBytes(BillPrintData(
          billNumber: '1', issuedAt: DateTime(2026), lorryNumber: 'LM-6435', materialType: empty,
          loadingSiteName: 'A', unloadingSiteName: 'B', supervisorName: 'C',
        ), const PrinterSettings()));
        expect(p.lines.where((l) => l.text.startsWith('Type')), isEmpty);
        final lorry = p.lines.indexWhere((l) => l.text == 'Lorry: LM-6435');
        expect(p.lines[lorry + 1].text, '-' * kDefaultCharsPerLine);
      }
    });

    test('4 trailing feed lines; "PRINT n" = this print\'s own number, never REPRINT', () {
      final first = buildBillBytes(longBill(), const PrinterSettings());
      expect(first.sublist(first.length - 3), [0x1B, 0x64, 4]);
      final p1 = parse(first);
      expect(p1.lines.where((l) => l.text.startsWith('PRINT ')).map((l) => l.text), ['PRINT 1']);
      expect(p1.lines.firstWhere((l) => l.text == 'PRINT 1').align, 1);
      // printCount = prints so far: 2 earlier prints -> this is PRINT 3.
      final re = parse(buildBillBytes(longBill(printCount: 2), const PrinterSettings()));
      final line = re.lines.firstWhere((l) => l.text.startsWith('PRINT '));
      expect(line.text, 'PRINT 3');
      expect(line.align, 1);
      for (final b in [first, buildBillBytes(longBill(printCount: 2), const PrinterSettings())]) {
        expect(String.fromCharCodes(b).contains('REPRINT'), isFalse);
      }
      expect(billPrintNumberLine(0), 'PRINT 1');
      expect(billPrintNumberLine(1), 'PRINT 2');
    });

    test('settings are clamped; spacing goes into ESC SP', () {
      final s = PrinterSettings(charsPerLine: 99, letterSpacing: 7);
      expect(s.charsPerLine, 32);
      expect(s.letterSpacing, 2);
      expect(PrinterSettings(charsPerLine: 1).charsPerLine, 24);
      expect(buildBillBytes(longBill(), s).sublist(8, 11), [0x1B, 0x20, 2]);
    });

    test('defaults for new installs', () {
      const d = PrinterSettings();
      expect([d.charsPerLine, d.letterSpacing, d.companyStyle, d.companyLetterSpacing, d.boldHeadings,
          d.bodyFont, d.doubleStrike, d.boldBody],
          [26, 2, CompanyNameStyle.bold, 2, false, BodyFont.a, false, false]);
      expect([kDefaultCharsPerLine, kDefaultLetterSpacing], [26, 2]);
    });

    test('suggested characters per line = floor(0.94 * 240 / (6.5 + spacing))', () {
      expect(suggestedCharsPerLine(0), 34);
      expect(suggestedCharsPerLine(1), 30);
      expect(suggestedCharsPerLine(2), 26);
      for (var ls = 0; ls <= 2; ls++) {
        expect(suggestedCharsPerLine(ls), (0.94 * 240 / (6.5 + ls)).floor());
      }
    });

    test('body font + double strike: sent at the start, reset at the end', () {
      for (final font in BodyFont.values) {
        for (final strike in [false, true]) {
          final s = PrinterSettings(bodyFont: font, doubleStrike: strike);
          final b = buildBillBytes(longBill(), s);
          final f = font == BodyFont.a ? 0 : 1;
          final g = strike ? 1 : 0;
          expect(b.sublist(0, 11), [0x1B, 0x40, 0x1B, 0x4D, f, 0x1B, 0x47, g, 0x1B, 0x20, 2], reason: '$font $strike');
          // Reset (GS ! 0, ESC E 0, ESC G 0, ESC M 0, ESC SP 0) then feed 4.
          expect(b.sublist(b.length - 18), [
            0x1D, 0x21, 0, 0x1B, 0x45, 0, 0x1B, 0x47, 0, 0x1B, 0x4D, 0, 0x1B, 0x20, 0, 0x1B, 0x64, 4,
          ]);
          final p = parse(b);
          expect(p.lines.every((l) => l.font == f && l.strike == strike), isTrue, reason: '$font $strike');
        }
      }
      expect(kBodyFontLabels, {BodyFont.a: 'Font A', BodyFont.b: 'Font B'});
    });

    test('bold body text: ESC E 1 on every non-heading line; headings follow Bold headings', () {
      final normal = parse(buildBillBytes(longBill(), const PrinterSettings()));
      expect(normal.lines.firstWhere((l) => l.text.startsWith('Lorry')).bold, isFalse);
      for (final bh in [false, true]) {
        final p = parse(buildBillBytes(longBill(), PrinterSettings(boldBody: true, boldHeadings: bh)));
        for (final l in p.lines.where((l) => l.text.isNotEmpty)) {
          final heading = kBillHeadings.contains(l.text);
          // The TEL line stays normal weight.
          expect(l.bold, heading ? bh : !l.text.startsWith('TEL:'), reason: '"${l.text}" bh=$bh');
        }
      }
      final b = buildBillBytes(longBill(), const PrinterSettings(boldBody: true));
      expect(b.sublist(b.length - 18, b.length - 12), [0x1D, 0x21, 0, 0x1B, 0x45, 0]); // bold reset
    });

    test('test print: bold at spacing 1-4, double width/height, headings, fake sample', () {
      const settings = PrinterSettings();
      final p = parse(buildTestPrintBytes(settings));
      expect(p.lines.first.text, '*** TEST PRINT ***');
      expect(p.lines.any((l) => l.text == 'NOT A REAL BILL'), isTrue);
      var last = 0;
      for (var n = 1; n <= 4; n++) {
        final i = p.lines.indexWhere((l) => l.text == 'SPACING $n');
        expect(i, greaterThan(last), reason: 'SPACING $n');
        last = i;
        expect(p.lines.sublist(i + 1, i + 3).map((l) => l.text), ['NODA CIVIMECH', 'ENGINEERING (PVT) LTD']);
        for (final l in p.lines.sublist(i + 1, i + 3)) {
          expect([l.bold, l.size, l.spacing, l.align], [true, 0, n, 1], reason: 'SPACING $n');
        }
      }
      for (final (label, size) in [('STYLE: DOUBLE WIDTH', 0x10), ('STYLE: DOUBLE HEIGHT', 0x01)]) {
        final i = p.lines.indexWhere((l) => l.text == label);
        expect(i, greaterThan(last), reason: label);
        last = i;
        expect(p.lines[i + 1].text, 'NODA CIVIMECH');
        expect(p.lines[i + 1].size, size, reason: label);
        final dash = p.lines.indexWhere((l) => l.text.startsWith('-'), i);
        expect(p.lines.sublist(i + 1, dash).every((l) => l.size == size), isTrue, reason: label);
        expect(p.lines[dash].size, 0);
      }
      expect(p.lines.where((l) => l.text == 'STYLE: BOLD'), isEmpty);
      final hn = p.lines.indexWhere((l) => l.text == 'HEADINGS NORMAL:');
      final hb = p.lines.indexWhere((l) => l.text == 'HEADINGS BOLD:');
      expect(hn, greaterThan(last));
      expect(hb, greaterThan(hn));
      expect([p.lines[hn + 1].text, p.lines[hn + 1].bold], ['LOADING SITE:', false]);
      expect([p.lines[hb + 1].text, p.lines[hb + 1].bold, p.lines[hb + 1].spacing], ['LOADING SITE:', true, 1]);
      expect(p.lines.indexWhere((l) => l.text.startsWith('SAMPLE BILL:')), greaterThan(hb));
      expect(p.lines.any((l) => l.text == 'Bill No: $kSampleBillNumber'), isTrue);
      expect(p.lines.any((l) => l.text == 'Type: EX-SOIL'), isTrue);
    });

    test('test print: CLARITY after the existing samples, 6 labelled variants, then the sample bill', () {
      for (final cpl in [26, 32]) {
        for (var ls = 0; ls <= 2; ls++) {
          // Current settings Font B + double strike: the variants override
          // them per line; the sample bill uses them again.
          final s = PrinterSettings(charsPerLine: cpl, letterSpacing: ls, bodyFont: BodyFont.b, doubleStrike: true);
          final p = parse(buildTestPrintBytes(s));
          final hb = p.lines.indexWhere((l) => l.text == 'HEADINGS BOLD:');
          final c = p.lines.indexWhere((l) => l.text == 'CLARITY');
          final sample = p.lines.indexWhere((l) => l.text.startsWith('SAMPLE BILL:'));
          expect(c, greaterThan(hb));
          expect(sample, greaterThan(c));
          expect(p.lines[c].bold, isTrue);
          var at = c;
          for (final (label, font, strike, bold) in [
            ('A', 0, false, false), ('B', 1, false, false),
            ('A + DOUBLE STRIKE', 0, true, false), ('B + DOUBLE STRIKE', 1, true, false),
            ('A + BOLD', 0, false, true), ('B + BOLD', 1, false, true),
          ]) {
            final i = p.lines.indexWhere((l) => l.text == label, at + 1);
            expect(i, greaterThan(at), reason: label);
            expect(i, lessThan(sample), reason: label);
            final body = p.lines.sublist(i + 1).takeWhile((l) => !l.text.startsWith('-')).toList();
            String words(Iterable<String> t) => t.join(' ').split(RegExp(r'\s+')).join(' ');
            expect(words(body.map((l) => l.text)), words(kClaritySampleLines), reason: '$label cpl=$cpl');
            if (cpl == 32) expect(body.map((l) => l.text), kClaritySampleLines, reason: label); // exact, no wrap
            for (final l in body) {
              expect([l.font, l.strike, l.bold, l.spacing, l.size], [font, strike, bold, ls, 0], reason: '$label "${l.text}"');
              expect(l.text.length, lessThanOrEqualTo(cpl));
            }
            at = i + body.length;
          }
          expect(kClaritySampleLines, [
            'LOADING SITE: WEWELPANAWA SITE', 'Lorry: LK-6085  Bill No: 4711', 'SUPERVISOR: Test supervisor',
          ]);
          // Sample bill is printed with the current settings again.
          for (final l in p.lines.sublist(sample)) {
            expect([l.font, l.strike], [1, true], reason: '"${l.text}"');
          }
          final lorry = p.lines.sublist(sample).firstWhere((l) => l.text.startsWith('Lorry'));
          expect([lorry.bold, lorry.spacing], [false, ls]);
        }
      }
    });

    test('test print labels a spacing that had to be lowered', () {
      const s = PrinterSettings(charsPerLine: 24, letterSpacing: 0);
      // Longest word 17 chars in 156 dots: fits at 7.5/8.5 dots, not at 9.5.
      final p = parse(buildTestPrintBytes(s, company: const BillCompany('NODA SUPERCALIFRAGILIS CO', '')));
      expect(p.lines.any((l) => l.text == 'SPACING 1'), isTrue);
      expect(p.lines.any((l) => l.text == 'SPACING 2'), isTrue);
      expect(p.lines.any((l) => l.text == 'SPACING 3 (FITS ONLY 2)'), isTrue);
      expect(p.lines.any((l) => l.text == 'SPACING 4 (FITS ONLY 2)'), isTrue);
    });

    test('calibration print: rulers 24..34 at the current spacing, each with LAST FULL LINE: n', () {
      for (var ls = 0; ls <= 2; ls++) {
        final s = PrinterSettings(letterSpacing: ls, bodyFont: BodyFont.b, doubleStrike: true);
        final b = buildCalibrationBytes(s);
        expect(b.sublist(0, 11), [0x1B, 0x40, 0x1B, 0x4D, 1, 0x1B, 0x47, 1, 0x1B, 0x20, ls]);
        expect(b.sublist(b.length - 18), [
          0x1D, 0x21, 0, 0x1B, 0x45, 0, 0x1B, 0x47, 0, 0x1B, 0x4D, 0, 0x1B, 0x20, 0, 0x1B, 0x64, 4,
        ]);
        final p = parse(b);
        expect(p.lines.any((l) => l.text == 'spacing $ls Font B'), isTrue);
        var last = -1;
        for (var n = 24; n <= 34; n++) {
          final i = p.lines.indexWhere((l) => l.text.length == n && l.text.startsWith('1234567890'));
          expect(i, greaterThan(last), reason: '$n');
          expect(p.lines[i].spacing, ls);
          expect(p.lines[i + 1].text, 'LAST FULL LINE: $n');
          last = i + 1;
        }
        expect(p.lines.any((l) => l.text == '#' * 28), isTrue);
        expect(p.lines.firstWhere((l) => l.size == 0x01).text, 'DOUBLE HEIGHT');
      }
    });
  });

  group('LoadingBillService', () {
    test('validateBillNumber', () {
      expect(validateBillNumber(''), isNotNull);
      expect(validateBillNumber('   '), isNotNull);
      expect(validateBillNumber(null), isNotNull);
      expect(validateBillNumber('කො12'), isNotNull);
      expect(validateBillNumber(' 12/A '), isNull);
    });

    test('bill number is exactly the typed record number; only the expected fields; no counters', () async {
      final db = await seed(bill: ' 4711 ');
      final bill = await issue(db, rec: record(bill: ' 4711 '), number: ' 4711 ');
      expect(bill.billNumber, '4711');
      final d = (await billDoc(db))!;
      expect(d.keys.toSet(), kExpectedBillFields);
      expect(d['billNumberSource'], 'record');
      expect(d['recordRef'], {'sessionId': 's1', 'recordId': 'r1', 'path': 'daily_sessions/s1/work_records/r1'});
      expect(d['printCount'], 0);
      expect(d['lorryNumber'], 'LM-6435');
      expect(d['materialType'], 'EX-SOIL'); // copied from work_records.category
      expect(bill.materialType, 'EX-SOIL');
      expect(bill.toPrintData().materialType, 'EX-SOIL');
      expect(d['unloadingSiteName'], 'KELANI YARD');
      expect((await db.collection('counters').get()).docs, isEmpty);
    });

    test('materialType is empty when the load has no category; load untouched', () async {
      final rec = {...record()}..remove('category');
      final db = await seedLoad(rec);
      final before = await workRecord(db);
      await issue(db, rec: rec);
      final d = (await billDoc(db))!;
      expect(d['materialType'], '');
      final p = parse(buildBillBytes(LoadingBill.fromMap('s1_r1', d).toPrintData(), const PrinterSettings()));
      expect(p.lines.where((l) => l.text.startsWith('Type')), isEmpty);
      expect(await workRecord(db), before);
      // Older bills saved before this field existed: no saved value.
      expect(LoadingBill.fromMap('old', {'billNumber': '1'}).materialType, '');
      expect(LoadingBill.fromMap('old', {'billNumber': '1'}).hasMaterialType, isFalse);
    });

    test("materialType comes from category; the load's own loadType (company/private) is untouched and not copied", () async {
      final db = await seed();
      final ref = db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1');
      await ref.update({'loadType': 'private'});
      final before = await workRecord(db);
      await issue(db, rec: {...record(), 'loadType': 'private'});
      final d = (await billDoc(db))!;
      expect(d['materialType'], 'EX-SOIL');
      expect(d.containsKey('loadType'), isFalse);
      expect(await workRecord(db), before);
      expect(before['loadType'], 'private');
    });

    test('entered number (load had none) is stored only on the bill', () async {
      final db = await seed(bill: '');
      final before = await workRecord(db);
      final bill = await issue(db, rec: record(bill: ''), number: ' 88 ');
      expect(bill.billNumber, '88');
      expect((await billDoc(db))!['billNumberSource'], 'entered');
      expect(await workRecord(db), before);
      expect((await db.collection('counters').get()).docs, isEmpty);
    });

    test('blank / non-ASCII number is refused and nothing is written', () async {
      final db = await seed(bill: '');
      await expectLater(issue(db, rec: record(bill: ''), number: '  '), throwsArgumentError);
      await expectLater(issue(db, rec: record(bill: ''), number: 'කො'), throwsArgumentError);
      expect(await billDoc(db), isNull);
    });

    test('reprint increments printCount; issuing again never makes a 2nd doc', () async {
      final db = await seed();
      final svc = LoadingBillService(db);
      final bill = await issue(db);
      await svc.recordPrint(bill, uid: 'sup1', name: 'S', lines: const [], charsPerLine: 26, via: 'bluetooth');
      await svc.recordPrint(bill.copyWith(printCount: 1), uid: 'admin1', name: 'Boss', lines: const [], charsPerLine: 26, via: 'bluetooth');
      await issue(db, number: 'OTHER');
      final all = await db.collection('loading_bills').get();
      expect(all.docs.length, 1);
      final d = all.docs.single.data();
      expect(d['printCount'], 2);
      expect(d['billNumber'], '4711');
      expect(d['lastPrintedByUid'], 'admin1');
      expect(d['lastPrintedByName'], 'Boss');
      expect(d.keys.toSet(), {...kExpectedBillFields, 'lastPrintedAt', 'lastPrintedByUid', 'lastPrintedByName'});
    });

    test('otherBillsWithNumber finds the same number on another load only', () async {
      final db = await seed();
      await issue(db, recordId: 'rX');
      final svc = LoadingBillService(db);
      expect((await svc.otherBillsWithNumber('4711', excludeBillId: 's1_r1')).single.id, 's1_rX');
      expect(await svc.otherBillsWithNumber('4711', excludeBillId: 's1_rX'), isEmpty);
      expect(await svc.otherBillsWithNumber('9999', excludeBillId: 's1_r1'), isEmpty);
    });

    test('permission helpers', () {
      expect(canPrintLoadingBill(viewerUid: 'sup1', viewerRole: 'supervisor', sessionSupervisorUid: 'sup1'), isTrue);
      expect(canPrintLoadingBill(viewerUid: 'x', viewerRole: 'admin', sessionSupervisorUid: 'sup1'), isTrue);
      expect(canPrintLoadingBill(viewerUid: 'x', viewerRole: 'owner', sessionSupervisorUid: 'sup1'), isTrue);
      expect(canPrintLoadingBill(viewerUid: 'x', viewerRole: 'supervisor', sessionSupervisorUid: 'sup1'), isFalse);
      expect(canPrintLoadingBill(viewerUid: 'x', viewerRole: 'management', sessionSupervisorUid: 'sup1'), isFalse);
      expect(canIssueLoadingBill(viewerUid: 'x', sessionSupervisorUid: 'sup1'), isFalse);
    });
  });

  group('Type line = what the supervisor selected when starting the load', () {
    Future<List<PLine>> printFirst(FakeFirebaseFirestore db, WidgetTester t, {Map<String, dynamic>? rec}) async {
      final printer = FakePrinter();
      final screenRec = rec ?? await workRecord(db);
      await t.pumpWidget(billScreen(db, printer: printer, rec: screenRec));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(printer.sent, hasLength(1));
      return parse(printer.sent.single.$2).lines;
    }

    String? typeLine(List<PLine> lines) {
      final i = lines.indexWhere((l) => l.text.startsWith('Lorry'));
      final next = lines[i + 1].text;
      return next.startsWith('Type') ? next : null;
    }

    test('both start flows store the selection in category', () {
      expect(kLoadingCategories, ['Sand Loading', 'Soil Loading', 'Rock Loading']);
      for (final c in kLoadingCategories) {
        expect(billMaterialTypeOf(startedLoad(category: c, viaQr: false)), c);
      }
      expect(billMaterialTypeOf(startedLoad(category: 'EX-SOIL', viaQr: true)), 'EX-SOIL');
      expect(billMaterialTypeOf(const {}), '');
      expect(billMaterialTypeOf(const {'category': '  Soil Loading '}), 'Soil Loading');
    });

    for (final loadType in ['company', 'private']) {
      testWidgets('"+ NEW WORK" Soil Loading ($loadType): Type line printed and saved', (t) async {
        final db = await seedLoad(startedLoad(category: 'Soil Loading', viaQr: false, loadType: loadType));
        final lines = await printFirst(db, t);
        expect(typeLine(lines), 'Type: Soil Loading');
        expect((await billDoc(db))!['materialType'], 'Soil Loading');
      });

      testWidgets('QR scan EX-SOIL ($loadType): Type line printed and saved', (t) async {
        final db = await seedLoad(startedLoad(category: 'EX-SOIL', viaQr: true, loadType: loadType));
        final lines = await printFirst(db, t);
        expect(typeLine(lines), 'Type: EX-SOIL');
        expect((await billDoc(db))!['materialType'], 'EX-SOIL');
      });
    }

    testWidgets('nothing selected: no Type line, materialType saved empty', (t) async {
      final db = await seedLoad(startedLoad(category: '', viaQr: false));
      final lines = await printFirst(db, t);
      expect(typeLine(lines), isNull);
      expect(lines.where((l) => l.text.startsWith('Type')), isEmpty);
      expect((await billDoc(db))!['materialType'], '');
    });

    testWidgets('long site category wraps with a 1-space indent, ASCII only, within cpl', (t) async {
      const long = 'EX-SOIL MIXED WITH GRAVEL – CUTTING';
      final db = await seedLoad(startedLoad(category: long, viaQr: true));
      final lines = await printFirst(db, t);
      final i = lines.indexWhere((l) => l.text == 'Type:');
      expect(i, greaterThan(0));
      final value = lines.skip(i + 1).takeWhile((l) => l.text.startsWith(' ')).map((l) => l.text).toList();
      expect(value.first, startsWith(' EX-SOIL'));
      expect(value.map((l) => l.trim()).join(' '), 'EX-SOIL MIXED WITH GRAVEL ? CUTTING');
      for (final l in lines) {
        expect(l.text.length, lessThanOrEqualTo(settingsWithPrinter.charsPerLine));
      }
    });

    testWidgets('edited after the start: issue uses the current value; the load is not changed', (t) async {
      final started = startedLoad(category: 'Sand Loading', viaQr: false);
      final db = await seedLoad(started);
      // Admin edits the category (Site Reports / Transport Record edit).
      final ref = db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1');
      await ref.update({'category': 'Rock Loading'});
      final before = await workRecord(db);
      // Screen opened with the older card data.
      final lines = await printFirst(db, t, rec: started);
      expect(typeLine(lines), 'Type: Rock Loading');
      expect((await billDoc(db))!['materialType'], 'Rock Loading');
      expect(await workRecord(db), before);
      expect(before.keys.toSet(), started.keys.toSet()); // no new fields on work_records
    });

    testWidgets('reprint uses the saved copy even if the load is edited later', (t) async {
      final db = await seedLoad(startedLoad(category: 'Soil Loading', viaQr: false));
      await printFirst(db, t);
      final ref = db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1');
      await ref.update({'category': 'Sand Loading'});
      final printer = FakePrinter();
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(billScreen(db, printer: printer, rec: await workRecord(db)));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(typeLine(parse(printer.sent.single.$2).lines), 'Type: Soil Loading');
      expect((await billDoc(db))!['materialType'], 'Soil Loading');
    });

    testWidgets('bill saved before the Type line existed: reprint shows the load type', (t) async {
      final db = await seedLoad(startedLoad(category: 'EX-SOIL', viaQr: true));
      final old = (await issue(db)).id;
      await db.collection('loading_bills').doc(old).update({'materialType': FieldValue.delete()});
      expect((await billDoc(db))!.containsKey('materialType'), isFalse);
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer, rec: await workRecord(db)));
      await settle(t);
      expect(find.text('Type: EX-SOIL'), findsOneWidget); // preview
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(typeLine(parse(printer.sent.single.$2).lines), 'Type: EX-SOIL');
      expect((await billDoc(db))!.containsKey('materialType'), isFalse); // nothing written back
    });

    test('other categories never get a Print bill button (not loading)', () {
      for (final c in kOtherCategories) {
        expect(startedLoad(category: c, viaQr: false)['isLoadingCategory'], isFalse);
      }
    });
  });

  group('LoadingBillScreen', () {
    testWidgets('Print saves first then prints directly; failure keeps the bill; reprint', (t) async {
      final db = await seed();
      final printer = FakePrinter()..failWith = const PrinterException(PrinterErrorKind.printerUnavailable);
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-preview')), findsOneWidget);
      expect(find.text('Type: EX-SOIL'), findsOneWidget); // preview
      expect(find.text('PRINT 1'), findsOneWidget); // preview of the first print
      expect(find.textContaining('REPRINT'), findsNothing);
      expect(find.textContaining('ignature'), findsNothing); // no signature UI
      expect(find.byKey(const ValueKey('bill-number-field')), findsNothing);
      await tapKey(t, 'bill-print');
      await settle(t);
      final d = (await billDoc(db))!;
      expect(d['billNumber'], '4711');
      expect(d['printCount'], 0);
      expect(find.textContaining('Could not reach the printer'), findsOneWidget);
      expect(find.textContaining('The bill is saved'), findsOneWidget);

      printer.failWith = null;
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(printer.sent, hasLength(1));
      final p = parse(printer.sent.single.$2);
      expect(p.lines.any((l) => l.text == 'Bill No: 4711'), isTrue);
      expect(p.lines.any((l) => l.text == 'Type: EX-SOIL'), isTrue);
      expect(p.lines.any((l) => l.text == 'PRINT 1'), isTrue);
      expect(p.lines.any((l) => l.text.contains('REPRINT')), isFalse);
      expect((await billDoc(db))!['printCount'], 1);
      // The preview now shows the next print's number.
      expect(find.text('PRINT 2'), findsOneWidget);
      expect(find.textContaining('REPRINT'), findsNothing);

      expect(find.text('Reprint'), findsOneWidget); // the button keeps its label
      await tapKey(t, 'bill-print');
      await settle(t);
      final p2 = parse(printer.sent.last.$2);
      expect(p2.lines.any((l) => l.text == 'PRINT 2'), isTrue);
      expect(p2.lines.any((l) => l.text.contains('REPRINT')), isFalse);
      expect((await billDoc(db))!['printCount'], 2);
      expect((await db.collection('loading_bills').get()).docs.length, 1);
      expect((await db.collection('counters').get()).docs, isEmpty);
    });

    testWidgets('load without bill number: message + field; must be typed (ASCII) before printing', (t) async {
      final db = await seed(bill: '');
      final before = await workRecord(db);
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer, rec: record(bill: '  ')));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-no-number')), findsOneWidget);
      ElevatedButton btn() => t.widget<ElevatedButton>(find.byKey(const ValueKey('bill-print')));
      expect(btn().onPressed, isNull);
      await t.enterText(find.byKey(const ValueKey('bill-number-field')), 'කො12');
      await t.pump();
      expect(btn().onPressed, isNull);
      expect(find.text('Use English letters, digits and symbols only.'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('bill-number-field')), '  B77  ');
      await t.pump();
      expect(btn().onPressed, isNotNull);
      await tapKey(t, 'bill-print');
      await settle(t);
      final d = (await billDoc(db))!;
      expect(d['billNumber'], 'B77');
      expect(d['billNumberSource'], 'entered');
      expect(parse(printer.sent.single.$2).lines.any((l) => l.text == 'Bill No: B77'), isTrue);
      expect(await workRecord(db), before); // never written back
      expect(find.byKey(const ValueKey('bill-number-field')), findsNothing);
    });

    testWidgets('same number only on an older bill (no registry doc): warning, not a block', (t) async {
      final db = await seed();
      await issue(db, recordId: 'rOther');
      // A bill saved before bill_numbers existed: no registry doc.
      await db.collection('bill_numbers').doc('4711').delete();
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-duplicate-warning')), findsOneWidget);
      expect(find.textContaining('lorry LM-6435'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('bill-duplicate-cancel')));
      await settle(t);
      expect(await billDoc(db), isNull);
      expect(printer.sent, isEmpty);

      await tapKey(t, 'bill-print');
      await settle(t);
      await t.tap(find.byKey(const ValueKey('bill-duplicate-continue')));
      await settle(t);
      expect((await billDoc(db))!['billNumber'], '4711');
      expect(printer.sent, hasLength(1));
    });

    testWidgets('same number in the registry (a newer bill): blocked, nothing saved', (t) async {
      final db = await seed();
      await issue(db, recordId: 'rOther', rec: record(bill: '4711'));
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer, rec: record(bill: ' 4711 ')));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-duplicate-warning')), findsNothing);
      expect(find.text('Bill number 4711 is already used by another bill'), findsOneWidget);
      expect(await billDoc(db), isNull);
      expect(printer.sent, isEmpty);
    });

    testWidgets('web: preview + save + browser/PDF print, no Bluetooth calls', (t) async {
      final db = await seed();
      final printer = FakePrinter()..failWith = const PrinterException(PrinterErrorKind.unknown, 'must not be called');
      Uint8List? pdf;
      webPrintOverride = (p) async {
        pdf = p;
        return true;
      };
      await t.pumpWidget(billScreen(db, printer: printer, web: true));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-web-note')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-preview')), findsOneWidget);
      expect(find.text('Print via browser / PDF'), findsOneWidget);
      await t.runAsync(() async {
        await tapKey(t, 'bill-print');
        await Future<void>.delayed(const Duration(milliseconds: 400));
      });
      await settle(t);
      expect(pdf, isNotNull);
      expect(String.fromCharCodes(pdf!.sublist(0, 4)), '%PDF');
      final d = (await billDoc(db))!;
      expect(d['printCount'], 1);
      expect(printer.sent, isEmpty);
    });

    testWidgets('admin (not owner) cannot issue, can reprint an issued bill', (t) async {
      final db = await seed(viewerRole: 'admin', viewerUid: 'admin1');
      await t.pumpWidget(billScreen(db, uid: 'admin1'));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-not-issued')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-print')), findsNothing);

      await issue(db);
      final printer = FakePrinter();
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(billScreen(db, uid: 'admin1', printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(printer.sent, hasLength(1));
      final d = (await billDoc(db))!;
      expect(d['printCount'], 1);
      expect(d['lastPrintedByUid'], 'admin1');
      expect(d['supervisorUid'], 'sup1');
    });

    testWidgets('admin does not get the bill number field for a load without one', (t) async {
      final db = await seed(viewerRole: 'admin', viewerUid: 'admin1', bill: '');
      await t.pumpWidget(billScreen(db, uid: 'admin1', rec: record(bill: '')));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-number-field')), findsNothing);
      expect(find.byKey(const ValueKey('bill-not-issued')), findsOneWidget);
    });

    testWidgets('another supervisor sees no print actions', (t) async {
      final db = await seed(viewerUid: 'sup2');
      await t.pumpWidget(billScreen(db, uid: 'sup2'));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-no-access')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-print')), findsNothing);
    });
  });

  group('PrinterSetupScreen', () {
    testWidgets('choose printer, save, test print with the CENTRAL style; calibration on Bill print style', (t) async {
      final printer = FakePrinter();
      PrinterSettings? saved;
      await t.binding.setSurfaceSize(const Size(390, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await styleDb();
      await saveCentralStyle(db, const PrinterSettings(companyStyle: CompanyNameStyle.doubleWidth));
      await t.pumpWidget(MaterialApp(
        home: PrinterSetupScreen(
          printerOverride: printer,
          isWebOverride: false,
          settingsLoader: () async => const PrinterSettings(),
          settingsSaver: (s) async => saved = s,
          firestoreOverride: db,
        ),
      ));
      await settle(t);
      expect(find.textContaining('ignature'), findsNothing);
      // No style controls for the phone (supervisors): printer + Test print only.
      for (final k in ['printer-cpl', 'printer-spacing', 'printer-frame', 'printer-company-style',
          'printer-bold-headings', 'printer-company-a-name', 'printer-calibration']) {
        expect(find.byKey(ValueKey(k)), findsNothing, reason: k);
      }
      expect(find.textContaining('version 1'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('printer-refresh')));
      await settle(t);
      await t.tap(find.byKey(const ValueKey('printer-device-AA:BB:CC:DD:EE:FF')));
      await settle(t);
      await t.tap(find.byKey(const ValueKey('printer-test')));
      await settle(t);
      expect(saved!.printerAddress, 'AA:BB:CC:DD:EE:FF');
      expect(printer.sent, hasLength(1));
      final p = parse(printer.sent.single.$2);
      expect(p.lines.where((l) => l.text.startsWith('SPACING ')).length, 4);
      expect(p.lines.where((l) => l.text.startsWith('STYLE: ')).length, 2);
      expect(p.lines.firstWhere((l) => l.text.startsWith('SAMPLE BILL:')).text, contains('Double width'));
      expect(t.takeException(), isNull);

      await t.pumpWidget(styleScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'printer-calibration');
      await settle(t);
      expect(printer.sent, hasLength(2));
      expect(parse(printer.sent.last.$2).lines.any((l) => l.text == '#' * 28), isTrue);
      expect(t.takeException(), isNull);
    });

    testWidgets('company letter spacing + bold headings controls save', (t) async {
      await t.binding.setSurfaceSize(const Size(390, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await styleDb();
      await t.pumpWidget(styleScreen(db));
      await settle(t);
      await t.tap(find.byKey(const ValueKey('printer-company-spacing')));
      await t.pumpAndSettle();
      await t.tap(find.text('4').last);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('printer-company-spacing-clamped')), findsNothing);
      await t.ensureVisible(find.byKey(const ValueKey('printer-bold-headings')));
      await t.tap(find.byKey(const ValueKey('printer-bold-headings')));
      await t.pump();
      await saveStyle(t);
      final saved = await centralStyle(db);
      expect([saved.companyLetterSpacing, saved.boldHeadings], [4, true]);
      // Double width can't fit spacing 4 -> the screen says what prints.
      await t.ensureVisible(find.byKey(const ValueKey('printer-company-style')));
      await t.tap(find.byKey(const ValueKey('printer-company-style')));
      await t.pumpAndSettle();
      await t.tap(find.text('Double width').last);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('printer-company-spacing-clamped')), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('suggested characters per line + Use suggestion, body font, double strike, bold body save', (t) async {
      await t.binding.setSurfaceSize(const Size(390, 1800));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await styleDb();
      // Saved central style: 32 chars at spacing 1 -> kept until the user taps.
      await saveCentralStyle(db, const PrinterSettings(charsPerLine: 32, letterSpacing: 1));
      await t.pumpWidget(styleScreen(db));
      await settle(t);
      expect(find.text('Suggested characters per line: 30'), findsOneWidget);
      await saveStyle(t);
      expect((await centralStyle(db)).charsPerLine, 32); // no automatic change
      await tapKey(t, 'printer-cpl-use-suggestion');
      await t.pump();
      expect(find.byKey(const ValueKey('printer-cpl-use-suggestion')), findsNothing);
      await tapKey(t, 'printer-body-font');
      await t.pumpAndSettle();
      await t.tap(find.text('Font B').last);
      await t.pumpAndSettle();
      await tapKey(t, 'printer-double-strike');
      await t.pump();
      await tapKey(t, 'printer-bold-body');
      await t.pump();
      await saveStyle(t);
      final saved = await centralStyle(db);
      expect([saved.charsPerLine, saved.bodyFont, saved.doubleStrike, saved.boldBody],
          [30, BodyFont.b, true, true]);
      // Spacing 2 -> suggestion 26.
      await tapKey(t, 'printer-spacing');
      await t.pumpAndSettle();
      await t.tap(find.text('2').last);
      await t.pumpAndSettle();
      expect(find.text('Suggested characters per line: 26'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('settings persist in SharedPreferences', (t) async {
      await const PrinterSettings(
        printerAddress: '11:22', printerName: 'P', charsPerLine: 30, letterSpacing: 0,
        companyStyle: CompanyNameStyle.doubleHeight, companyLetterSpacing: 3, boldHeadings: true,
        companyAName: 'A CO', companyAPhone: '011', companyBName: 'B CO', companyBPhone: '022',
        bodyFont: BodyFont.b, doubleStrike: true, boldBody: true, frame: FrameStyle.boxGbk,
      ).save();
      final s = await PrinterSettings.load();
      expect([s.printerAddress, s.charsPerLine, s.letterSpacing, s.companyStyle, s.companyLetterSpacing,
          s.boldHeadings, s.bodyFont, s.doubleStrike, s.boldBody, s.frame,
          s.companyAName, s.companyAPhone, s.companyBName, s.companyBPhone],
          ['11:22', 30, 0, CompanyNameStyle.doubleHeight, 3, true, BodyFont.b, true, true, FrameStyle.boxGbk,
          'A CO', '011', 'B CO', '022']);
      // New install: nothing saved -> new defaults.
      SharedPreferences.setMockInitialValues({});
      final d = await PrinterSettings.load();
      expect([d.charsPerLine, d.letterSpacing, d.companyStyle, d.companyLetterSpacing, d.boldHeadings,
          d.bodyFont, d.doubleStrike, d.boldBody, d.frame,
          d.companyAName, d.companyAPhone, d.companyBName, d.companyBPhone],
          [26, 2, CompanyNameStyle.bold, 2, false, BodyFont.a, false, false, FrameStyle.none,
          'NODA CIVIMECH ENGINEERING (PVT) LTD', '0112405727', 'CEYLON MINERAL CORPORATION (PVT) LTD', '0112405727']);
      // Existing install with saved values keeps them (no automatic change).
      SharedPreferences.setMockInitialValues({
        'receipt_printer.charsPerLine': 28, 'receipt_printer.letterSpacing': 1,
      });
      final old = await PrinterSettings.load();
      expect([old.charsPerLine, old.letterSpacing], [28, 1]);
    });
  });

  group('Company on bill', () {
    test('defaults: (a) NODA, (b) CEYLON MINERAL, phone 0112405727 for both', () {
      const s = PrinterSettings();
      expect(BillCompanyChoice.profile(s, CompanyOption.a), const BillCompany(kNoda, '0112405727'));
      expect(BillCompanyChoice.profile(s, CompanyOption.b), const BillCompany(kCeylon, '0112405727'));
      const c = BillCompanyChoice();
      expect([c.option, c.lastProfile, c.error], [CompanyOption.a, CompanyOption.a, null]);
      expect(c.resolve(s), const BillCompany(kNoda, '0112405727'));
    });

    test('custom name: validation; phone = own number, else the last profile chosen', () {
      const s = PrinterSettings(companyAPhone: '011-A', companyBPhone: '011-B');
      expect(validateCompanyName(''), isNotNull);
      expect(validateCompanyName('   '), isNotNull);
      expect(validateCompanyName('ශ්‍රී LANKA'), isNotNull);
      expect(validateCompanyName('X' * 46), isNotNull);
      expect(validateCompanyName('  ${'X' * 45}  '), isNull); // trimmed
      expect(validateCompanyPhone(''), isNull); // optional
      expect(validateCompanyPhone('0' * 21), isNotNull);
      var c = const BillCompanyChoice().copyWith(option: CompanyOption.b).copyWith(option: CompanyOption.custom);
      expect(c.lastProfile, CompanyOption.b);
      expect(c.error, isNotNull); // no name yet
      c = c.copyWith(customName: '  ABC TRADERS  ');
      expect(c.error, isNull);
      expect(c.resolve(s), const BillCompany('ABC TRADERS', '011-B'));
      c = c.copyWith(customPhone: ' 077 1234567 ');
      expect(c.resolve(s), const BillCompany('ABC TRADERS', '077 1234567'));
      expect(c.copyWith(customName: 'කො').error, isNotNull);
    });

    test('choice is remembered on the phone; new phone = (a)', () async {
      expect((await BillCompanyChoice.load()).option, CompanyOption.a);
      await const BillCompanyChoice().copyWith(option: CompanyOption.b).copyWith(
        option: CompanyOption.custom, customName: 'ABC', customPhone: '077',
      ).save();
      final l = await BillCompanyChoice.load();
      expect([l.option, l.customName, l.customPhone, l.lastProfile], [CompanyOption.custom, 'ABC', '077', CompanyOption.b]);
    });

    test('name split on word boundaries at 24/26/28/32, frame on/off: every line fits, no word broken', () {
      for (final name in [kNoda, kCeylon]) {
        for (final cpl in [24, 26, 28, 32]) {
          for (var ls = 0; ls <= 2; ls++) {
            for (final frame in FrameStyle.values) {
              for (final style in CompanyNameStyle.values) {
                final s = PrinterSettings(charsPerLine: cpl, letterSpacing: ls, companyStyle: style, frame: frame);
                final lines = companyNameLines(name, s, style);
                final why = '$name cpl=$cpl ls=$ls ${frame.name} ${style.name}';
                expect(lines.map((l) => l.text).join(' '), name, reason: why);
                for (final l in lines) {
                  expect([l.bold, l.align], [true, kAlignCenter], reason: why);
                  if (frame == FrameStyle.none) {
                    expect(lineWidthDots(l.text.length, l.charSpacing!, doubleWidth: l.doubleWidth),
                        lessThanOrEqualTo(paperWidthDots(s)), reason: why);
                  } else {
                    expect(l.charSpacing, isNull, reason: why); // body spacing inside a frame
                    expect(l.textColumns, lessThanOrEqualTo(contentWidth(s)), reason: why);
                  }
                }
              }
            }
          }
        }
      }
      expect(splitBalanced(kNoda, 26), ['NODA CIVIMECH', 'ENGINEERING (PVT) LTD']);
      expect(splitBalanced(kNoda, 19), ['NODA CIVIMECH', 'ENGINEERING', '(PVT) LTD']);
      expect(splitBalanced(kCeylon, 19), ['CEYLON MINERAL', 'CORPORATION', '(PVT) LTD']);
      expect(splitBalanced(kNoda, 40), [kNoda]);
    });

    test('TEL line: centered, normal weight, after the name, before the dashed line; none without a phone', () {
      for (final frame in FrameStyle.values) {
        final s = PrinterSettings(frame: frame, boldBody: true);
        final p = parse(buildBillBytes(longBill(company: kCeylon), s));
        final lines = frame == FrameStyle.none ? p.lines : p.lines.sublist(1);
        String t(PLine l) => inner(l).trim();
        final tel = lines.indexWhere((l) => t(l) == 'TEL: 0112405727');
        expect(tel, greaterThan(0), reason: frame.name);
        expect(lines.take(tel).map(t).join(' '), kCeylon, reason: frame.name);
        expect(lines[tel].bold, isFalse, reason: frame.name);
        expect(t(lines[tel + 1]), startsWith('---'), reason: frame.name);
        if (frame == FrameStyle.none) {
          expect(lines[tel].align, kAlignCenter);
        } else {
          final pad = inner(lines[tel]);
          final left = pad.length - pad.trimLeft().length;
          final right = pad.length - pad.trimRight().length;
          expect((left - right).abs(), lessThanOrEqualTo(1), reason: frame.name); // centered by spaces
        }
        final none = parse(buildBillBytes(longBill(company: kCeylon, phone: ''), s));
        expect(none.lines.where((l) => l.text.contains('TEL')), isEmpty);
      }
    });

    testWidgets('selector: default (a); (b) remembered; saved name + phone on the bill; reprint uses the saved copy', (t) async {
      await t.binding.setSurfaceSize(const Size(390, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await seed();
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      expect(find.text(kNoda), findsWidgets); // dropdown shows (a)
      await tapKey(t, 'bill-company');
      await t.pumpAndSettle();
      await t.tap(find.text(kCeylon).last);
      await t.pumpAndSettle();
      expect((await BillCompanyChoice.load()).option, CompanyOption.b);
      expect(find.text('CEYLON MINERAL'), findsOneWidget); // preview
      await tapKey(t, 'bill-print');
      await settle(t);
      final d = (await billDoc(db))!;
      expect([d['companyName'], d['companyPhone']], [kCeylon, '0112405727']);
      var lines = parse(printer.sent.single.$2).lines.map((l) => l.text).toList();
      expect(lines.take(3), ['CEYLON MINERAL', 'CORPORATION (PVT) LTD', 'TEL: 0112405727']);
      expect(find.byKey(const ValueKey('bill-company')), findsNothing); // issued: no selector
      expect(find.byKey(const ValueKey('bill-company-saved')), findsOneWidget);
      // Selection changes later; the reprint still prints the saved company.
      await const BillCompanyChoice(option: CompanyOption.custom, customName: 'OTHER CO').save();
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      lines = parse(printer.sent.last.$2).lines.map((l) => l.text).toList();
      expect(lines.take(3), ['CEYLON MINERAL', 'CORPORATION (PVT) LTD', 'TEL: 0112405727']);
      expect(lines.any((l) => l.contains('OTHER')), isFalse);
    });

    testWidgets('custom name: required, ASCII, max 45; own phone saved; remembered', (t) async {
      await t.binding.setSurfaceSize(const Size(390, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await seed();
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-company');
      await t.pumpAndSettle();
      await t.tap(find.text('Other (type a name)').last);
      await t.pumpAndSettle();
      ElevatedButton button() => t.widget<ElevatedButton>(find.byKey(const ValueKey('bill-print')));
      expect(button().onPressed, isNull); // no name yet
      await t.enterText(find.byKey(const ValueKey('bill-company-custom-name')), 'කො TRADERS');
      await t.pump();
      expect(button().onPressed, isNull);
      expect(find.text('Use English letters, numbers and symbols only.'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('bill-company-custom-name')), 'X' * 46);
      await t.pump();
      expect(button().onPressed, isNull);
      await t.enterText(find.byKey(const ValueKey('bill-company-custom-name')), '  ABC TRADERS  ');
      await t.enterText(find.byKey(const ValueKey('bill-company-custom-phone')), '077 1234567');
      await t.pump();
      expect(button().onPressed, isNotNull);
      await tapKey(t, 'bill-print');
      await settle(t);
      final d = (await billDoc(db))!;
      expect([d['companyName'], d['companyPhone']], ['ABC TRADERS', '077 1234567']);
      final l = await BillCompanyChoice.load();
      expect([l.option, l.customName, l.customPhone], [CompanyOption.custom, '  ABC TRADERS  ', '077 1234567']);
      // Next load on this phone starts with the custom name typed.
      final db2 = await seed();
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(billScreen(db2, printer: printer));
      await settle(t);
      expect(find.text('  ABC TRADERS  '), findsOneWidget);
    });

    test('old bills without companyPhone: name only, no TEL line', () {
      final old = LoadingBill.fromMap('old', {
        'billNumber': '1', 'companyName': 'NODA CIVIMECH ENGINEERING', 'lorryNumber': 'L', 'materialType': '',
      });
      expect(old.companyPhone, isNull);
      final p = parse(buildBillBytes(old.toPrintData(), const PrinterSettings()));
      expect(p.lines.first.text, 'NODA CIVIMECH ENGINEERING');
      expect(p.lines[1].text, startsWith('---'));
      expect(p.lines.where((l) => l.text.contains('TEL')), isEmpty);
    });
  });

  group('Frame', () {
    test('defaults and inner widths: Simple cpl-4, Double cpl-6, Box even width-6', () {
      expect(const PrinterSettings().frame, FrameStyle.none);
      expect(kFrameStyleLabels[FrameStyle.boxGbk], 'Box drawing (GBK, experimental)');
      for (final cpl in [24, 26, 28, 32]) {
        expect(contentWidthFor(cpl, FrameStyle.none), cpl);
        expect(contentWidthFor(cpl, FrameStyle.simpleAscii), cpl - 4);
        expect(contentWidthFor(cpl, FrameStyle.doubleAscii), cpl - 6);
        expect(contentWidthFor(cpl, FrameStyle.boxGbk), cpl - 6);
      }
      expect(contentWidthFor(27, FrameStyle.boxGbk), 20); // odd: 26 columns wide
      expect(frameOuterColumns(27, FrameStyle.boxGbk), 26);
    });

    for (final frame in FrameStyle.values.where((f) => f != FrameStyle.none)) {
      test('${frame.name}: whole bill framed, every line same width, borders on every line, nothing wraps', () {
        for (final cpl in [24, 26, 28, 32]) {
          for (var ls = 0; ls <= 2; ls++) {
            for (final style in CompanyNameStyle.values) {
              for (final bh in [false, true]) {
                final s = PrinterSettings(charsPerLine: cpl, letterSpacing: ls, frame: frame, companyStyle: style, boldHeadings: bh);
                final bill = longBill(printCount: 2, company: kCeylon);
                final content = buildBillLines(bill, s);
                final b = buildBillBytes(bill, s);
                final lines = parse(b).lines;
                final why = 'cpl=$cpl ls=$ls ${style.name} bh=$bh';
                // top edge + one framed line per content line + bottom edge
                expect(lines.length, content.length + 2, reason: why);
                final width = frameOuterColumns(cpl, frame);
                for (final l in lines) {
                  expect(l.columns, width, reason: '$why "${l.text}"');
                  expect(l.oneSpacing, isTrue, reason: '$why "${l.text}"');
                  expect(l.spacing, ls, reason: why);
                  expect(l.align, kAlignLeft, reason: why);
                }
                final (top, bottom, side) = switch (frame) {
                  FrameStyle.simpleAscii => (RegExp(r'^\+-+\+$'), RegExp(r'^\+-+\+$'), '|'),
                  FrameStyle.doubleAscii => (RegExp(r'^=+$'), RegExp(r'^=+$'), '||'),
                  _ => (RegExp(r'^┌─+┐$'), RegExp(r'^└─+┘$'), '│'),
                };
                expect(lines.first.text, matches(top), reason: why);
                expect(lines.last.text, matches(bottom), reason: why);
                for (final l in lines.sublist(1, lines.length - 1)) {
                  expect(l.text, startsWith('$side '), reason: why);
                  expect(l.text, endsWith(' $side'), reason: why);
                  // Borders normal weight/size; only the text inside styled.
                  final borders = [...l.chars.take(side.length), ...l.chars.skip(l.chars.length - side.length)];
                  expect(borders.every((c) => !c.bold && c.size == 0), isTrue, reason: why);
                }
                // The inner text is the content, unchanged (nothing wraps).
                for (var i = 0; i < content.length; i++) {
                  expect(inner(lines[i + 1]).trim(), content[i].text.trim(), reason: why);
                }
                // Dashed / dotted lines use the inner width.
                final iw = contentWidthFor(cpl, frame);
                expect(content.where((l) => l.text.startsWith('-')).every((l) => l.text == '-' * iw), isTrue, reason: why);
                expect(content.any((l) => l.text == 'Sign: ${'.' * (iw - 6)}'), isTrue, reason: why);
                // 4 feed lines after the frame: reset + ESC d 4 at the very end.
                expect(b.sublist(b.length - 3), [0x1B, 0x64, 4]);
              }
            }
          }
        }
      });
    }

    test('no frame: nothing changes (no border, ESC a center, full width)', () {
      final a = buildBillBytes(longBill(), const PrinterSettings());
      final p = parse(a);
      expect(p.lines.any((l) => l.text.contains('|') || l.text.contains('+')), isFalse);
      expect(p.lines.firstWhere((l) => l.text == 'LOADING DETAILS').align, kAlignCenter);
      expect(p.lines.where((l) => l.text.startsWith('-')).every((l) => l.text == '-' * 26), isTrue);
      expect(a.contains(0x1C), isFalse); // no FS (Chinese mode) commands
    });

    test('box (GBK): FS & + FS S on before the top edge, GBK box codes, FS S 0 0 + FS . after the bottom edge', () {
      for (var ls = 0; ls <= 2; ls++) {
        final s = PrinterSettings(frame: FrameStyle.boxGbk, letterSpacing: ls);
        final b = buildBillBytes(longBill(), s);
        final on = [0x1C, 0x26, 0x1C, 0x53, 0, 2 * ls];
        const off = [0x1C, 0x53, 0, 0, 0x1C, 0x2E];
        int find(List<int> pat, [int from = 0]) {
          for (var i = from; i <= b.length - pat.length; i++) {
            var ok = true;
            for (var j = 0; j < pat.length && ok; j++) {
              ok = b[i + j] == pat[j];
            }
            if (ok) return i;
          }
          return -1;
        }
        final i = find(on);
        expect(i, greaterThan(0), reason: 'ls=$ls');
        // ┌ is the first thing printed after the switch (only ESC a before it).
        expect(b.indexOf(0xA9, i), lessThan(b.indexOf(0x0A, i)));
        expect(b.sublist(b.indexOf(0xA9, i), b.indexOf(0xA9, i) + 2), [0xA9, 0xB0]);
        final j = find(off);
        expect(j, greaterThan(i));
        expect(find(on, i + 1), -1); // once per bill
        expect(b.sublist(j - 3, j), [0xA9, 0xBC, 0x0A]); // ┘ then LF, then back to ASCII
        // Only box codes are >= 0x80, and only inside Chinese mode.
        for (var k = 0; k < b.length; k++) {
          if (b[k] >= 0x80) expect(k > i && k < j, isTrue);
        }
        expect(b.sublist(j + off.length, j + off.length + 3), [0x1D, 0x21, 0]); // then the reset
        expect(kGbkBoxBytes, {
          '┌': [0xA9, 0xB0], '┐': [0xA9, 0xB4], '└': [0xA9, 0xB8], '┘': [0xA9, 0xBC],
          '─': [0xA9, 0xA4], '│': [0xA9, 0xA6],
        });
      }
    });

    test('test print: FRAME section after CLARITY, each style labelled with the sample header; sample bill in the current frame', () {
      for (final current in FrameStyle.values) {
        final s = PrinterSettings(frame: current);
        final bytes = buildTestPrintBytes(s, company: const BillCompany(kCeylon, '0112405727'));
        final p = parse(bytes);
        final texts = p.lines.map((l) => l.text).toList();
        final clarity = texts.indexOf('CLARITY');
        final frameIdx = texts.indexOf('FRAME');
        final sample = texts.indexWhere((t) => t.startsWith('SAMPLE BILL:'));
        expect(frameIdx, greaterThan(clarity));
        expect(sample, greaterThan(frameIdx));
        expect(texts.sublist(sample, texts.indexOf('', sample)).join(' '), contains('frame ${kFrameStyleLabels[current]}'));
        var at = frameIdx;
        for (final f in FrameStyle.values) {
          final label = 'FRAME: ${kFrameStyleLabels[f]!.toUpperCase()}';
          final firstWord = wrapWords(label, 26).first;
          final i = texts.indexOf(firstWord, at + 1);
          expect(i, greaterThan(at), reason: f.name);
          final end = texts.indexOf('', i);
          final block = p.lines.sublist(i, end).map((l) => inner(l).trim()).toList();
          for (final want in ['CEYLON MINERAL', 'TEL: 0112405727', 'LOADING DETAILS', 'Bill No: $kSampleBillNumber', 'Lorry: XX-0000', 'Type: EX-SOIL']) {
            expect(block, contains(want), reason: '${f.name} $want');
          }
          final framed = p.lines.sublist(i, end).where((l) => l.text.contains('CEYLON')).single;
          switch (f) {
            case FrameStyle.none:
              expect(framed.text, 'CEYLON MINERAL');
            case FrameStyle.simpleAscii:
              expect(framed.text, startsWith('| '));
            case FrameStyle.doubleAscii:
              expect(framed.text, startsWith('|| '));
            case FrameStyle.boxGbk:
              expect(framed.text, startsWith('│ '));
              expect(framed.chinese, isTrue);
          }
          at = end;
        }
        // Sample bill framed as set.
        final afterSample = p.lines.sublist(texts.indexOf('', sample) + 1);
        if (current == FrameStyle.none) {
          expect(afterSample.first.text, 'CEYLON MINERAL');
        } else {
          expect(afterSample.first.columns, frameOuterColumns(26, current));
          expect(inner(afterSample[1]).trim(), 'CEYLON MINERAL');
        }
        // Back to ASCII mode right after each box frame (FS . after the
        // last box code; nothing >= 0x80 follows it).
        final lastBox = bytes.lastIndexOf(0xA9);
        var lastOff = -1;
        for (var k = 0; k + 6 <= bytes.length; k++) {
          if (listEquals(bytes.sublist(k, k + 6), const [0x1C, 0x53, 0, 0, 0x1C, 0x2E])) lastOff = k;
        }
        expect(lastOff, greaterThan(lastBox)); // ASCII mode again after the last box code
        // The last line is framed as set; feed lines come after.
        expect(bytes.sublist(bytes.length - 3), [0x1B, 0x64, 4]);
      }
    });

    test('web/PDF: box characters become ASCII; border option builds a PDF', () async {
      expect(pdfFrameText('┌──┐ │ x │ └──┘'), '+--+ | x | +--+');
      final lines = buildBillLines(longBill(), const PrinterSettings());
      final plain = await buildBillPdf(lines, const PrinterSettings());
      final boxed = await buildBillPdf(lines, const PrinterSettings(), border: true);
      expect(plain, isNotEmpty);
      expect(boxed, isNot(equals(plain)));
    });

    test('preview shows GBK box characters 2 columns wide', () {
      expect(previewFrameText('┌──┐', right: false), '┌─────┐'.replaceAll('─────', '──────'));
      expect(previewFrameText('│ ', right: false), '│  ');
      expect(previewFrameText(' │', right: true), '  │');
    });

    testWidgets('setup: frame, inner width hint + narrow warning, company profiles saved, invalid profile blocks save', (t) async {
      await t.binding.setSurfaceSize(const Size(390, 2200));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await styleDb();
      await t.pumpWidget(styleScreen(db));
      await settle(t);
      expect(find.byKey(const ValueKey('printer-frame-inner')), findsNothing);
      await tapKey(t, 'printer-frame');
      await t.pumpAndSettle();
      await t.tap(find.text('Double ASCII').last);
      await t.pumpAndSettle();
      expect(find.text('Inside the frame: 20 at 26 per line (now 20 at 26)'), findsOneWidget);
      expect(find.byKey(const ValueKey('printer-frame-narrow')), findsOneWidget); // 20 < 22
      await tapKey(t, 'printer-frame');
      await t.pumpAndSettle();
      await t.tap(find.text('Simple ASCII').last);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('printer-frame-narrow')), findsNothing); // 22
      await t.enterText(find.byKey(const ValueKey('printer-company-b-phone')), '0777 000111');
      await t.enterText(find.byKey(const ValueKey('printer-company-a-name')), '');
      await t.pump();
      await saveStyle(t);
      expect((await db.collection('settings').doc('loadingBillPrint').get()).exists, isFalse);
      expect(find.textContaining('Company (a): Type the company name.'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('printer-company-a-name')), 'NODA CIVIMECH ENGINEERING (PVT) LTD');
      await t.pump();
      await saveStyle(t);
      final saved = await centralStyle(db);
      expect([saved.frame, saved.companyAName, saved.companyBPhone],
          [FrameStyle.simpleAscii, kNoda, '0777 000111']);
      await tapKey(t, 'printer-frame');
      await t.pumpAndSettle();
      await t.tap(find.text('Box drawing (GBK, experimental)').last);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('printer-frame-gbk-note')), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  });

  group('Saved printer, one tap', () {
    // Real SharedPreferences (mocked store): the screen reads and writes the
    // same keys as Printer setup.
    Widget screen(FakeFirebaseFirestore db, FakePrinter printer) => MaterialApp(
      home: LoadingBillScreen(
        sessionId: 's1',
        recordId: 'r1',
        record: record(),
        loadingSiteId: 'site1',
        loadingSiteName: 'SITE A',
        supervisorName: 'SUP ONE',
        firestoreOverride: db,
        currentUidOverride: 'sup1',
        isWebOverride: false,
        printerOverride: printer,
        settingsLoader: PrinterSettings.load,
      ),
    );

    // Printer setup "Save": a full settings save, no printer contact.
    // An admin saves a change to the central style (settings/loadingBillPrint).
    Future<void> setupSaves(FakeFirebaseFirestore db, PrinterSettings Function(PrinterSettings) change) async =>
        saveCentralStyle(db, change(await centralStyle(db)));

    Future<void> seedOldBill(FakeFirebaseFirestore db) =>
        db.collection('loading_bills').doc('s1_r1').set({
          'billNumber': '777',
          'billYear': 2025,
          'recordRef': {'sessionId': 's1', 'recordId': 'r1'},
          'companyName': 'OLD COMPANY LTD', // saved before companyPhone existed
          'issuedAt': Timestamp.fromDate(DateTime(2025, 3, 1, 9)),
          'lorryNumber': 'LM-6435',
          'materialType': 'EX-SOIL',
          'loadingSiteName': 'SITE A',
          'unloadingSiteName': 'KELANI YARD',
          'supervisorUid': 'sup1',
          'supervisorName': 'SUP ONE',
          'printCount': 1,
        });

    testWidgets('first print asks for the printer once and saves it; the next print does not ask', (t) async {
      final db = await seed();
      final printer = FakePrinter();
      await t.pumpWidget(screen(db, printer));
      await settle(t);
      expect(find.text('Printer: not chosen yet'), findsOneWidget);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-printer-picker')), findsOneWidget);
      expect(printer.sent, isEmpty);
      expect((await billDoc(db))!['billNumber'], '4711'); // saved before printing
      await t.tap(find.byKey(const ValueKey('bill-printer-pick-AA:BB:CC:DD:EE:FF')));
      await settle(t);
      expect(printer.sent, hasLength(1));
      expect(printer.sent.single.$1, 'AA:BB:CC:DD:EE:FF');
      final saved = await PrinterSettings.load();
      expect([saved.printerAddress, saved.printerName], ['AA:BB:CC:DD:EE:FF', 'Qsprinter']);
      expect(find.text('Printer: Qsprinter'), findsOneWidget);

      // Second print (reprint): straight to the printer.
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-printer-picker')), findsNothing);
      expect(printer.sent, hasLength(2));

      // A new screen (next bill) reuses the saved printer with no selection.
      final db2 = await seed();
      final printer2 = FakePrinter();
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(screen(db2, printer2));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-printer-picker')), findsNothing);
      expect(printer2.sent.single.$1, 'AA:BB:CC:DD:EE:FF');
    });

    testWidgets('picking only the printer keeps every other saved setting', (t) async {
      SharedPreferences.setMockInitialValues({});
      await const PrinterSettings(letterSpacing: 0, frame: FrameStyle.doubleAscii, companyAName: 'ACME LTD').save();
      final db = await seed();
      await t.pumpWidget(screen(db, FakePrinter()));
      await settle(t);
      await tapKey(t, 'bill-printer-change');
      await settle(t);
      await t.tap(find.byKey(const ValueKey('bill-printer-pick-AA:BB:CC:DD:EE:FF')));
      await settle(t);
      final s = await PrinterSettings.load();
      expect([s.printerAddress, s.letterSpacing, s.frame, s.companyAName],
          ['AA:BB:CC:DD:EE:FF', 0, FrameStyle.doubleAscii, 'ACME LTD']);
      expect(find.text('Printer: Qsprinter'), findsOneWidget);
    });

    testWidgets('cancelling the first-time choice keeps the bill saved and offers Retry / Change printer', (t) async {
      final db = await seed();
      final printer = FakePrinter();
      await t.pumpWidget(screen(db, printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      await t.tap(find.byKey(const ValueKey('bill-printer-pick-cancel')));
      await settle(t);
      expect(find.textContaining('No printer chosen'), findsOneWidget);
      expect(find.textContaining('The bill is saved'), findsOneWidget);
      expect((await billDoc(db))!['printCount'], 0);
      expect(find.byKey(const ValueKey('bill-printer-retry')), findsOneWidget);
      await tapKey(t, 'bill-printer-error-change');
      await settle(t);
      await t.tap(find.byKey(const ValueKey('bill-printer-pick-AA:BB:CC:DD:EE:FF')));
      await settle(t);
      expect(printer.sent, hasLength(1));
      expect(find.byKey(const ValueKey('bill-printer-retry')), findsNothing);
    });

    testWidgets('unreachable saved printer: Retry and Change printer, bill stays saved', (t) async {
      await settingsWithPrinter.save();
      final db = await seed();
      final printer = FakePrinter()..failWith = const PrinterException(PrinterErrorKind.printerUnavailable);
      await t.pumpWidget(screen(db, printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(find.byKey(const ValueKey('bill-printer-picker')), findsNothing);
      expect(find.textContaining('Could not reach the printer'), findsOneWidget);
      expect(find.textContaining('The bill is saved'), findsOneWidget);
      expect((await billDoc(db))!['billNumber'], '4711');
      expect(find.byKey(const ValueKey('bill-printer-retry')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-printer-error-change')), findsOneWidget);

      // Retry while still off: same message, nothing sent.
      await tapKey(t, 'bill-printer-retry');
      await settle(t);
      expect(printer.sent, isEmpty);
      expect(find.textContaining('Could not reach the printer'), findsOneWidget);

      // Printer back: Retry prints to the saved printer.
      printer.failWith = null;
      await tapKey(t, 'bill-printer-retry');
      await settle(t);
      expect(printer.sent.single.$1, 'AA:BB:CC:DD:EE:FF');
      expect(find.byKey(const ValueKey('bill-error')), findsNothing);
      expect(find.byKey(const ValueKey('bill-printer-retry')), findsNothing);
      expect((await billDoc(db))!['printCount'], 1);
    });

    testWidgets('a central style change reaches the next print of a new bill', (t) async {
      await settingsWithPrinter.save();
      final db = await seed();
      final printer = FakePrinter();
      await t.pumpWidget(screen(db, printer));
      await settle(t);
      await tapKey(t, 'bill-print'); // issues with company (a)
      await settle(t);
      final before = parse(printer.sent.last.$2);
      expect(before.lines.any((l) => l.text.startsWith('+-')), isFalse);

      // Printer setup: frame + letter spacing + a renamed profile (a).
      await setupSaves(db, (s) => s.copyWith(frame: FrameStyle.simpleAscii, letterSpacing: 0,
          companyAName: 'RENAMED PROFILE LTD'));
      await tapKey(t, 'bill-print'); // reprint of the bill just issued
      await settle(t);
      final after = parse(printer.sent.last.$2);
      expect(listEquals(printer.sent.first.$2, printer.sent.last.$2), isFalse);
      expect(after.lines.first.text, startsWith('+-'));
      expect(after.lines.where((l) => l.text.isNotEmpty).every((l) => l.text.length == 26), isTrue);
      expect(after.lines.firstWhere((l) => l.text.startsWith('| Bill No')).chars.first.spacing, 0);
      // The bill keeps the company saved when it was issued.
      final names = after.lines.map((l) => inner(l).trim()).join(' ');
      expect(names, contains('NODA CIVIMECH'));
      expect(names, isNot(contains('RENAMED')));
      expect((await billDoc(db))!['companyName'], 'NODA CIVIMECH ENGINEERING (PVT) LTD');
      expect((await billDoc(db))!.keys.where((k) => k.contains('frame') || k.contains('pacing')), isEmpty);
    });

    testWidgets('a central style change reaches the next print of an old bill reprint', (t) async {
      await settingsWithPrinter.save();
      final db = await seed();
      await seedOldBill(db);
      final printer = FakePrinter();
      await t.pumpWidget(screen(db, printer));
      await settle(t);
      expect(find.text('Company on bill: OLD COMPANY LTD'), findsOneWidget);
      await tapKey(t, 'bill-print');
      await settle(t);
      final a = parse(printer.sent.last.$2);
      expect(a.lines.any((l) => l.text.startsWith('||')), isFalse);

      await setupSaves(db, (s) => s.copyWith(frame: FrameStyle.doubleAscii, charsPerLine: 32));
      await tapKey(t, 'bill-print');
      await settle(t);
      final b = parse(printer.sent.last.$2);
      expect(b.lines.first.text, '=' * 32);
      expect(b.lines.any((l) => inner(l).trim() == 'OLD COMPANY LTD'), isTrue);
      expect(b.lines.any((l) => l.text.contains('TEL:')), isFalse); // old bill: no phone saved
      expect(b.lines.any((l) => inner(l).trim().startsWith('Bill No: 777')), isTrue);
      final d = (await billDoc(db))!;
      expect([d['companyName'], d.containsKey('companyPhone')], ['OLD COMPANY LTD', false]);
    });

    testWidgets('Change on the Printer line saves a new printer without printing', (t) async {
      await settingsWithPrinter.save();
      final db = await seed();
      final printer = _TwoPrinters();
      await t.pumpWidget(screen(db, printer));
      await settle(t);
      expect(find.text('Printer: Qsprinter'), findsOneWidget);
      await tapKey(t, 'bill-printer-change');
      await settle(t);
      await t.tap(find.byKey(const ValueKey('bill-printer-pick-11:22:33:44:55:66')));
      await settle(t);
      expect(printer.sent, isEmpty);
      expect(find.text('Printer: Spare printer'), findsOneWidget);
      expect((await PrinterSettings.load()).printerAddress, '11:22:33:44:55:66');
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(printer.sent.single.$1, '11:22:33:44:55:66');
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('printer line and Retry / Change printer: no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        await settingsWithPrinter.copyWith(printerName: 'QSPRINTER LQ58 WAREHOUSE NUMBER TWO LONG NAME').save();
        final db = await seed();
        final printer = FakePrinter()..failWith = const PrinterException(PrinterErrorKind.printerUnavailable);
        await t.pumpWidget(screen(db, printer));
        await settle(t);
        expect(t.takeException(), isNull);
        await tapKey(t, 'bill-print');
        await settle(t);
        expect(find.byKey(const ValueKey('bill-printer-retry')), findsOneWidget);
        expect(t.takeException(), isNull);
        await tapKey(t, 'bill-printer-error-change');
        await settle(t);
        expect(find.byKey(const ValueKey('bill-printer-picker')), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }
  });

  group('Start New Work: Loading Type', () {
    Future<FakeFirebaseFirestore> sitesDb({List<String>? siteOptions, List<String> master = const []}) async {
      final db = FakeFirebaseFirestore();
      await db.collection('sites').doc('site1').set({
        'name': 'SITE A',
        'availableCategories': ?siteOptions,
      });
      await db.collection('sites').doc('u1').set({'name': 'KELANI YARD', 'location': 'COLOMBO'});
      for (var i = 0; i < master.length; i++) {
        await db.collection('loading_availability_options').add({
          'name': master[i],
          'createdAt': Timestamp.fromDate(DateTime(2026, 1, 1 + i)),
        });
      }
      return db;
    }

    Widget dialog(FakeFirebaseFirestore db, List<List<Object?>> out, {String siteId = 'site1'}) => MaterialApp(
      home: Scaffold(
        body: NewWorkDialog(
          loadingCategories: kLoadingCategories,
          otherCategories: kOtherCategories,
          currentSiteId: siteId,
          firestoreOverride: db,
          onSubmit: (c, truck, bill, unl, km, sm, drv, cube, op, lt, isLoading) =>
              out.add([c, truck, bill, unl, km, lt, isLoading]),
        ),
      ),
    );

    Future<void> pickFrom(WidgetTester t, String dropdownKey, String item) async {
      await tapKey(t, dropdownKey);
      await t.pumpAndSettle();
      await t.tap(find.text(item).last);
      await t.pumpAndSettle();
    }

    test('options: the site Availability list as stored, else the master list in Availability order', () async {
      final own = await sitesDb(siteOptions: ['Soil', 'Sand', 'Mud', 'EX-SOIL', ''], master: ['IGNORED']);
      expect(await loadNewWorkLoadingTypes(own, 'site1'), ['Soil', 'Sand', 'Mud', 'EX-SOIL']);
      final fallback = await sitesDb(master: ['Soil', 'EX-SOIL', 'Mud']);
      expect(await loadNewWorkLoadingTypes(fallback, 'site1'), ['Soil', 'EX-SOIL', 'Mud']);
      final emptyList = await sitesDb(siteOptions: [], master: ['Sand']);
      expect(await loadNewWorkLoadingTypes(emptyList, 'site1'), ['Sand']);
      expect(await loadNewWorkLoadingTypes(await sitesDb(), 'site1'), isEmpty);
    });

    testWidgets('"Loading Type" lists the site options; a loading submit saves the text, isLoadingCategory true', (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final db = await sitesDb(siteOptions: ['Soil', 'Sand', 'Mud', 'EX-SOIL'], master: ['Rock']);
      final out = <List<Object?>>[];
      await t.pumpWidget(dialog(db, out));
      await t.pumpAndSettle();
      expect(find.text('Loading Type'), findsOneWidget);
      expect(find.text('Work Category'), findsNothing);
      await tapKey(t, 'new-work-loading-type');
      await t.pumpAndSettle();
      for (final o in ['Soil', 'Sand', 'Mud', 'EX-SOIL']) {
        expect(find.text('$o 🚛'), findsWidgets);
      }
      expect(find.text('Rock 🚛'), findsNothing);
      expect(find.text('Sand Loading 🚛'), findsNothing);
      expect(find.text('Idle'), findsNothing); // other work is a separate choice
      await t.tap(find.text('Mud 🚛').last);
      await t.pumpAndSettle();

      await t.enterText(find.widgetWithText(TextField, 'Enter or choose truck number'), 'LK-6085');
      await t.enterText(find.widgetWithText(TextField, 'Bill Number *'), '4711');
      await t.tap(find.text('Private Load'));
      await t.pumpAndSettle();
      await t.tap(find.text('Search or type unloading site name'));
      await t.pumpAndSettle();
      await t.tap(find.text('KELANI YARD'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, 'Distance (KM) *'), '12');
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(out, [
        ['Mud', 'LK-6085', '4711', 'KELANI YARD', 12.0, 'private', true],
      ]);
    });

    testWidgets('fallback to the master list when the site has none; nothing configured shows a message', (t) async {
      final db = await sitesDb(master: ['Soil', 'EX-SOIL']);
      await t.pumpWidget(dialog(db, []));
      await t.pumpAndSettle();
      await tapKey(t, 'new-work-loading-type');
      await t.pumpAndSettle();
      expect(find.text('Soil 🚛'), findsWidgets);
      expect(find.text('EX-SOIL 🚛'), findsWidgets);

      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(dialog(await sitesDb(), []));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('new-work-no-loading-types')), findsOneWidget);
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(find.text('Please select a loading type.'), findsOneWidget);
    });

    testWidgets('"Other work" keeps the old non-load list under Work Category; isLoadingCategory false', (t) async {
      final db = await sitesDb(siteOptions: ['Soil']);
      final out = <List<Object?>>[];
      await t.pumpWidget(dialog(db, out));
      await t.pumpAndSettle();
      await pickFrom(t, 'new-work-loading-type', 'Soil 🚛');
      await tapKey(t, 'new-work-kind-other');
      await t.pumpAndSettle();
      expect(find.text('Work Category'), findsOneWidget);
      expect(find.text('Select Truck'), findsNothing); // the Soil choice was cleared
      await tapKey(t, 'new-work-category');
      await t.pumpAndSettle();
      for (final c in kOtherCategories) {
        expect(find.text(c), findsWidgets);
      }
      expect(find.text('Soil 🚛'), findsNothing);
      await t.tap(find.text('Idle').last);
      await t.pumpAndSettle();
      await t.tap(find.text('START'));
      await t.pumpAndSettle();
      expect(out, [
        ['Idle', null, null, null, null, 'company', false],
      ]);
    });

    testWidgets('the bill Type line copies the loading type chosen at Start New Work', (t) async {
      final load = startedLoad(category: 'Mud', viaQr: false);
      expect(load['isLoadingCategory'], isTrue);
      final db = await seedLoad(load);
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer, rec: load));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-type-selector')), findsNothing);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await billDoc(db))!['materialType'], 'Mud');
      final p = parse(printer.sent.single.$2);
      expect(p.lines.any((l) => l.text == 'Type: Mud'), isTrue);
      expect(p.lines.any((l) => l.text == 'LOADING DETAILS'), isTrue);
      expect(p.lines.any((l) => l.text.contains('LOADING BILL')), isFalse);
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('dialog: no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        final db = await sitesDb(siteOptions: ['EX-SOIL MIXED WITH GRAVEL AND CRUSHED ROCK FROM THE CUTTING', 'Mud']);
        await t.pumpWidget(dialog(db, []));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        await pickFrom(t, 'new-work-loading-type', 'EX-SOIL MIXED WITH GRAVEL AND CRUSHED ROCK FROM THE CUTTING 🚛');
        expect(t.takeException(), isNull);
        await tapKey(t, 'new-work-kind-other');
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      });
    }
  });

  group('Heading', () {
    test('LOADING DETAILS on the bill, the Test print and the web/PDF lines', () {
      final bill = parse(buildBillBytes(sampleBill(), const PrinterSettings()));
      expect(bill.lines.where((l) => l.text == 'LOADING DETAILS'), hasLength(1));
      final framed = parse(buildBillBytes(sampleBill(), const PrinterSettings(frame: FrameStyle.simpleAscii)));
      expect(framed.lines.any((l) => inner(l).trim() == 'LOADING DETAILS'), isTrue);
      final test = parse(buildTestPrintBytes(const PrinterSettings()));
      expect(test.lines.where((l) => inner(l).trim() == 'LOADING DETAILS').length, greaterThanOrEqualTo(5));
      expect(buildBillLines(sampleBill(), const PrinterSettings()).any((l) => l.text == 'LOADING DETAILS'), isTrue);
      expect(test.lines.any((l) => l.text.contains('LOADING BILL')), isFalse);
    });

    testWidgets('preview shows LOADING DETAILS', (t) async {
      final db = await seed();
      await t.pumpWidget(billScreen(db));
      await settle(t);
      expect(find.text('LOADING DETAILS'), findsOneWidget);
    });
  });

  group('Company change after printing', () {
    const kNodaFull = 'NODA CIVIMECH ENGINEERING (PVT) LTD';
    const kCeylonFull = 'CEYLON MINERAL CORPORATION (PVT) LTD';

    Future<(FakeFirebaseFirestore, FakePrinter)> printedBill(WidgetTester t, {String role = 'supervisor', String uid = 'sup1'}) async {
      final db = await seed(viewerRole: role, viewerUid: uid);
      final printer = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect((await billDoc(db))!['printCount'], 1);
      return (db, printer);
    }

    Future<void> choose(WidgetTester t, String item) async {
      await tapKey(t, 'bill-company-edit');
      await t.pumpAndSettle();
      await t.tap(find.text(item).last);
      await t.pumpAndSettle();
    }

    test('who may change: owner supervisor, admin, owner; not other supervisors or management', () {
      bool can(String uid, String role) =>
          canChangeBillCompany(viewerUid: uid, viewerRole: role, sessionSupervisorUid: 'sup1');
      expect([can('sup1', 'supervisor'), can('a', 'admin'), can('o', 'owner'), can('x', 'supervisor'), can('m', 'management')],
          [true, true, true, false, false]);
    });

    testWidgets('confirm -> bill doc updated with audit fields; next print uses the new company; printCount kept', (t) async {
      final (db, printer) = await printedBill(t);
      expect(find.byKey(const ValueKey('bill-company-edit')), findsOneWidget);
      await choose(t, kCeylonFull);
      expect(find.byKey(const ValueKey('bill-company-change-confirm')), findsOneWidget);
      expect(find.textContaining('Change company from $kNodaFull to $kCeylonFull?'), findsOneWidget);
      final before = (await billDoc(db))!;
      await t.tap(find.byKey(const ValueKey('bill-company-change-ok')));
      await settle(t);
      final d = (await billDoc(db))!;
      expect(d['companyName'], kCeylonFull);
      expect(d['companyPhone'], '0112405727');
      expect(d['previousCompanyName'], kNodaFull);
      expect(d['companyChangedAt'], isA<Timestamp>());
      expect(d['companyChangedByUid'], 'sup1');
      expect(d['companyChangedByName'], 'Viewer');
      for (final k in before.keys.where((k) => k != 'companyName' && k != 'companyPhone')) {
        expect(d[k], before[k], reason: k);
      }
      expect(d['printCount'], 1);
      expect(d.keys.toSet().difference(before.keys.toSet()),
          {'previousCompanyName', 'companyChangedAt', 'companyChangedByUid', 'companyChangedByName'});
      expect(find.textContaining('Company on bill: $kCeylonFull'), findsOneWidget);

      await tapKey(t, 'bill-print');
      await settle(t);
      final names = parse(printer.sent.last.$2).lines.map((l) => l.text).join(' ');
      expect(names, contains('CEYLON MINERAL'));
      expect(names, isNot(contains('NODA')));
      expect((await billDoc(db))!['printCount'], 2);

      // A later screen (reprint) reads the saved new company too.
      await t.pumpWidget(const SizedBox());
      final printer2 = FakePrinter();
      await t.pumpWidget(billScreen(db, printer: printer2));
      await settle(t);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(parse(printer2.sent.single.$2).lines.map((l) => l.text).join(' '), contains('CEYLON MINERAL'));
    });

    testWidgets('cancel changes nothing', (t) async {
      final (db, printer) = await printedBill(t);
      final before = (await billDoc(db))!;
      await choose(t, kCeylonFull);
      await t.tap(find.byKey(const ValueKey('bill-company-change-cancel')));
      await settle(t);
      expect(await billDoc(db), before);
      expect(find.descendant(of: find.byKey(const ValueKey('bill-company-edit')), matching: find.text(kNodaFull)),
          findsOneWidget);
      await tapKey(t, 'bill-print');
      await settle(t);
      expect(parse(printer.sent.last.$2).lines.map((l) => l.text).join(' '), contains('NODA'));
    });

    testWidgets('Other: typed name, validated, confirm; phone from the last profile', (t) async {
      final (db, _) = await printedBill(t);
      await choose(t, 'Other (type a name)');
      expect(find.byKey(const ValueKey('bill-company-change-confirm')), findsNothing); // asks only after typing
      await t.enterText(find.byKey(const ValueKey('bill-company-edit-name')), 'NEW SITE ÄB');
      await t.pump();
      expect(t.widget<OutlinedButton>(find.byKey(const ValueKey('bill-company-apply'))).onPressed, isNull);
      await t.enterText(find.byKey(const ValueKey('bill-company-edit-name')), '  ACME HAULAGE LTD ');
      await t.pump();
      await tapKey(t, 'bill-company-apply');
      await t.pumpAndSettle();
      expect(find.textContaining('to ACME HAULAGE LTD?'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('bill-company-change-ok')));
      await settle(t);
      final d = (await billDoc(db))!;
      expect([d['companyName'], d['companyPhone'], d['previousCompanyName']],
          ['ACME HAULAGE LTD', '0112405727', kNodaFull]);
    });

    testWidgets('admin can change; another supervisor cannot', (t) async {
      final db = await seed(viewerRole: 'admin', viewerUid: 'adm');
      await issue(db);
      await t.pumpWidget(billScreen(db, uid: 'adm'));
      await settle(t);
      await choose(t, kCeylonFull);
      await t.tap(find.byKey(const ValueKey('bill-company-change-ok')));
      await settle(t);
      final d = (await billDoc(db))!;
      expect([d['companyName'], d['companyChangedByUid'], d['previousCompanyName']],
          [kCeylonFull, 'adm', 'NODA CIVIMECH ENGINEERING']);

      await t.pumpWidget(const SizedBox());
      final db2 = await seed(viewerRole: 'supervisor', viewerUid: 'sup2');
      await issue(db2);
      await t.pumpWidget(billScreen(db2, uid: 'sup2'));
      await settle(t);
      expect(find.byKey(const ValueKey('bill-company-edit')), findsNothing);
      expect(find.byKey(const ValueKey('bill-company-saved')), findsOneWidget);
    });

    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('company editor: no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        await printedBill(t);
        expect(t.takeException(), isNull);
        await choose(t, 'Other (type a name)');
        await t.enterText(find.byKey(const ValueKey('bill-company-edit-name')), 'X' * 45);
        await t.pump();
        expect(t.takeException(), isNull);
        await tapKey(t, 'bill-company-apply');
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      });
    }
  });

  group('layout', () {
    for (final size in const [Size(360, 740), Size(390, 844), Size(1200, 900)]) {
      testWidgets('no overflow at ${size.width.toInt()} px', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        final db = await seed(bill: '');
        await saveCentralStyle(db, const PrinterSettings(companyStyle: CompanyNameStyle.doubleWidth, frame: FrameStyle.boxGbk));
        await t.pumpWidget(billScreen(db, rec: {
          ...record(bill: ''),
          'unloadingSiteName': 'A VERY LONG UNLOADING SITE NAME THAT WRAPS ON PAPER',
        }));
        await settle(t);
        expect(t.takeException(), isNull);
        await tapKey(t, 'bill-company');
        await t.pumpAndSettle();
        await t.tap(find.text('Other (type a name)').last);
        await t.pumpAndSettle();
        await t.enterText(find.byKey(const ValueKey('bill-company-custom-name')), 'X' * 45);
        await t.pump();
        expect(t.takeException(), isNull);
        await t.enterText(find.byKey(const ValueKey('bill-number-field')), '12345');
        await t.pump();
        await tapKey(t, 'bill-print');
        await settle(t);
        expect(t.takeException(), isNull);
        await t.pumpWidget(MaterialApp(
          home: PrinterSetupScreen(printerOverride: FakePrinter(), isWebOverride: false,
              settingsLoader: () async => settingsWithPrinter, firestoreOverride: db),
        ));
        await settle(t);
        expect(t.takeException(), isNull);
        await t.pumpWidget(styleScreen(db));
        await settle(t);
        expect(t.takeException(), isNull);
      });
    }
  });

  testWidgets('Site Reports: reprint icon only for admin/owner on supervisor loads', (t) async {
    await t.binding.setSurfaceSize(const Size(2400, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    for (final (role, expected) in [('admin', true), ('owner', true), ('management', false)]) {
      final db = FakeFirebaseFirestore();
      final today = DateTime.now();
      final ymd = '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
      await db.collection('users').doc('me').set({'name': 'Me', 'role': role, 'canEditReports': true});
      await db.collection('daily_sessions').doc('s1').set({'supervisorUid': 'sup1', 'date': ymd});
      await db.collection('daily_sessions').doc('s1').collection('work_records').doc('r1').set({
        'isLoadingCategory': true, 'date': ymd, 'truckNumber': 'T1', 'siteName': 'A', 'siteId': 'x',
        'machineName': 'M', 'supervisorName': 'S',
      });
      await db.collection('manual_site_reports').doc('m1').set({'date': ymd, 'isManualEntry': true, 'truckNumber': 'T2'});
      ReferenceCollectionCache.reset();
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(MaterialApp(
        home: ManagementSiteReportsScreen(firestoreOverride: db, currentUidOverride: 'me'),
      ));
      await settle(t);
      expect(find.byKey(const ValueKey('reprint-bill-r1')), expected ? findsOneWidget : findsNothing, reason: role);
      expect(find.byKey(const ValueKey('reprint-bill-m1')), findsNothing);
    }
  });
}

class _TwoPrinters extends FakePrinter {
  @override
  Future<List<PrinterDevice>> pairedDevices() async => const [
    PrinterDevice('Qsprinter', 'AA:BB:CC:DD:EE:FF'),
    PrinterDevice('Spare printer', '11:22:33:44:55:66'),
  ];
}
