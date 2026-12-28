// Loading Bill: saved in loading_bills/{sessionId}_{recordId} (one bill per
// load, ever), printed on the 58 mm Bluetooth printer (Android) or via the
// browser / PDF (web). Both supervisors sign the PAPER with a pen. The bill
// is ALWAYS saved before printing; a print failure never loses it.
//
// Bill No = exactly the billNumber the supervisor typed on the load
// (work_records.billNumber). If the load has none, the supervisor types it
// here; it is stored ONLY in the loading_bills doc (never written back to
// the work_record). No auto-generated numbers, no counters.
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import 'bill_print_style.dart';
import 'receipt_printer.dart';

const String kLoadingBillsCollection = 'loading_bills';

String loadingBillDocId(String sessionId, String recordId) =>
    '${sessionId}_$recordId';

bool _isAdminOrOwner(String? role) => role == 'admin' || role == 'owner';

// Who may open / reprint a bill: the session's own supervisor, or
// admin/owner.
bool canPrintLoadingBill({
  required String? viewerUid,
  required String? viewerRole,
  required String? sessionSupervisorUid,
}) =>
    _isAdminOrOwner(viewerRole) ||
    (viewerUid != null && viewerUid == sessionSupervisorUid);

// Who may change the company on an already saved (or printed) bill: the
// supervisor who owns the load, or admin/owner. Same people who may print.
bool canChangeBillCompany({
  required String? viewerUid,
  required String? viewerRole,
  required String? sessionSupervisorUid,
}) =>
    canPrintLoadingBill(viewerUid: viewerUid, viewerRole: viewerRole, sessionSupervisorUid: sessionSupervisorUid);

// Who may ISSUE (first save) a bill: only the loading supervisor who owns
// the session.
bool canIssueLoadingBill({
  required String? viewerUid,
  required String? sessionSupervisorUid,
}) => viewerUid != null && viewerUid == sessionSupervisorUid;

// null = OK. Trimmed, non-empty, printable ASCII only.
String? validateBillNumber(String? raw) {
  final v = (raw ?? '').trim();
  if (v.isEmpty) return 'Type the bill number.';
  if (!isPrintableAscii(v)) {
    return 'Use English letters, digits and symbols only.';
  }
  return null;
}

class LoadingBill {
  final String id;
  final String billNumber;
  final int billYear;
  final String sessionId;
  final String recordId;
  final String companyName; // the full name chosen when first saved
  final String? companyPhone; // null on bills saved before it existed
  final DateTime? issuedAt;
  final String lorryNumber;
  final String materialType; // copy of work_records.category at issue time
  // False for bills saved before the Type line existed (no materialType
  // key at all): those print the load's current category instead.
  final bool hasMaterialType;
  final String? loadingSiteId;
  final String loadingSiteName;
  final String? unloadingSiteId;
  final String unloadingSiteName;
  final String supervisorUid;
  final String supervisorName;
  final int printCount;
  final String? createdByUid;

  const LoadingBill({
    required this.id,
    required this.billNumber,
    required this.billYear,
    required this.sessionId,
    required this.recordId,
    required this.companyName,
    this.companyPhone,
    required this.issuedAt,
    required this.lorryNumber,
    this.materialType = '',
    this.hasMaterialType = true,
    required this.loadingSiteId,
    required this.loadingSiteName,
    required this.unloadingSiteId,
    required this.unloadingSiteName,
    required this.supervisorUid,
    required this.supervisorName,
    required this.printCount,
    required this.createdByUid,
  });

  factory LoadingBill.fromMap(String id, Map<String, dynamic> d) {
    final ref = (d['recordRef'] as Map?) ?? const {};
    return LoadingBill(
      id: id,
      billNumber: (d['billNumber'] ?? '').toString(),
      billYear: (d['billYear'] as num?)?.toInt() ?? 0,
      sessionId: (ref['sessionId'] ?? '').toString(),
      recordId: (ref['recordId'] ?? '').toString(),
      companyName: (d['companyName'] ?? '').toString(),
      companyPhone: d['companyPhone'] as String?,
      issuedAt: (d['issuedAt'] as Timestamp?)?.toDate(),
      lorryNumber: (d['lorryNumber'] ?? '').toString(),
      materialType: (d['materialType'] ?? '').toString(),
      hasMaterialType: d.containsKey('materialType'),
      loadingSiteId: d['loadingSiteId'] as String?,
      loadingSiteName: (d['loadingSiteName'] ?? '').toString(),
      unloadingSiteId: d['unloadingSiteId'] as String?,
      unloadingSiteName: (d['unloadingSiteName'] ?? '').toString(),
      supervisorUid: (d['supervisorUid'] ?? '').toString(),
      supervisorName: (d['supervisorName'] ?? '').toString(),
      printCount: (d['printCount'] as num?)?.toInt() ?? 0,
      createdByUid: d['createdByUid'] as String?,
    );
  }

  LoadingBill copyWith({int? printCount, String? companyName, String? companyPhone}) => LoadingBill(
    id: id,
    billNumber: billNumber,
    billYear: billYear,
    sessionId: sessionId,
    recordId: recordId,
    companyName: companyName ?? this.companyName,
    companyPhone: companyPhone ?? this.companyPhone,
    issuedAt: issuedAt,
    lorryNumber: lorryNumber,
    materialType: materialType,
    hasMaterialType: hasMaterialType,
    loadingSiteId: loadingSiteId,
    loadingSiteName: loadingSiteName,
    unloadingSiteId: unloadingSiteId,
    unloadingSiteName: unloadingSiteName,
    supervisorUid: supervisorUid,
    supervisorName: supervisorName,
    printCount: printCount ?? this.printCount,
    createdByUid: createdByUid,
  );

  // A reprint uses the saved copy. `recordForOldBill` (the load) is only
  // read for a bill saved before the Type line existed.
  BillPrintData toPrintData({DateTime? fallbackIssuedAt, Map<String, dynamic>? recordForOldBill}) => BillPrintData(
    // Always the saved company; no phone saved -> no TEL line.
    companyName: companyName,
    companyPhone: companyPhone ?? '',
    billNumber: billNumber,
    issuedAt: issuedAt ?? fallbackIssuedAt ?? DateTime.now(),
    lorryNumber: lorryNumber,
    materialType: hasMaterialType || recordForOldBill == null
        ? materialType
        : billMaterialTypeOf(recordForOldBill),
    loadingSiteName: loadingSiteName,
    unloadingSiteName: unloadingSiteName,
    supervisorName: supervisorName,
    printCount: printCount,
  );
}

// The load type the supervisor selected when starting the load: both
// "+ NEW WORK" (Work Category: Sand/Soil/Rock Loading) and the QR scan
// (the site's Loading Categories, e.g. EX-SOIL) store it in
// work_records.category. Copied exactly as the supervisor saw it.
String billMaterialTypeOf(Map<String, dynamic> record) =>
    (record['category'] ?? '').toString().trim();

// ------------------------------------------------- automatic bill number
// Per supervisor: users/{uid}.autoBillNumber (missing = false = the
// supervisor-typed load billNumber, as before). Switched by admin / owner
// in Manage Users (admin_management.dart setAutoBillNumberForUser).
// (The old global settings/loadingBills.autoBillNumber is no longer read.)
bool autoBillNumberOn(Map<String, dynamic>? userData) => userData?['autoBillNumber'] == true;

// One global running number: counters/loadingBill_global.value, shown with
// at least 4 digits (0001, 0002 ... 9999, 10000 ...). The old per-year
// counters (counters/loadingBill_{yyyy}) are no longer used.
const String kCountersCollection = 'counters';
const String kGlobalBillCounterId = 'loadingBill_global';
String formatAutoBillNumber(int n) => n.toString().padLeft(4, '0');
// Taken numbers are skipped; after this many in a row the issue stops.
const int kMaxAutoNumberTries = 50;

// Registry of every bill number used by a bill issued from now on:
// bill_numbers/{id} {billId, supervisorUid, source, createdAt}, created in
// the SAME transaction as the bill, so a number can never be used twice.
const String kBillNumbersCollection = 'bill_numbers';

// Trimmed, upper-case: "  b77 " and "B77" are the same number.
String normalizeBillNumber(String n) => n.trim().toUpperCase();

// Firestore doc id for a bill number: the normalised number with '%' and
// '/' (not allowed in an id) percent-encoded; "." / ".." / "__x__" (also
// not allowed) get their first character encoded.
String billNumberDocId(String n) {
  var id = normalizeBillNumber(n).replaceAll('%', '%25').replaceAll('/', '%2F');
  if (id == '.' || id == '..') id = '%2E${id.substring(1)}';
  if (id.startsWith('__') && id.endsWith('__')) id = '%5F${id.substring(1)}';
  return id;
}

class BillNumberTakenException implements Exception {
  final String number;
  const BillNumberTakenException(this.number);
  String get message => 'Bill number $number is already used by another bill';
  @override
  String toString() => message;
}

class NoFreeBillNumberException implements Exception {
  const NoFreeBillNumberException();
  String get message =>
      'No free automatic bill number found after $kMaxAutoNumberTries tries. '
      'Ask the admin to check the bill numbers.';
  @override
  String toString() => message;
}

// ------------------------------------------------------- printed copies
// loading_bills/{billId}/prints/{printId}: one immutable copy per print.
const String kBillPrintsCollection = 'prints';

// The printed lines, as stored on a copy (short keys, defaults omitted).
List<Map<String, dynamic>> billLinesToMaps(List<BillLine> lines) => [
  for (final l in lines)
    {
      't': l.text,
      if (l.align != kAlignLeft) 'a': l.align,
      if (l.bold) 'b': true,
      if (l.size != kSizeNormal) 's': l.size,
      if (l.frameLeft.isNotEmpty) 'fl': l.frameLeft,
      if (l.frameRight.isNotEmpty) 'fr': l.frameRight,
    },
];

List<BillLine> billLinesFromMaps(Object? raw) => [
  for (final m in (raw as List?) ?? const [])
    if (m is Map)
      BillLine(
        (m['t'] ?? '').toString(),
        align: (m['a'] as num?)?.toInt() ?? kAlignLeft,
        bold: m['b'] == true,
        size: (m['s'] as num?)?.toInt() ?? kSizeNormal,
        frameLeft: (m['fl'] ?? '').toString(),
        frameRight: (m['fr'] ?? '').toString(),
      ),
];

class LoadingBillService {
  final FirebaseFirestore db;
  // Test seam: how transactions run (a test can simulate a retry after a
  // concurrent write). Production: db.runTransaction.
  final Future<T> Function<T>(TransactionHandler<T> handler)? txRunner;
  LoadingBillService(this.db, {this.txRunner});

  Future<T> _transaction<T>(TransactionHandler<T> h) =>
      txRunner != null ? txRunner!<T>(h) : db.runTransaction<T>(h);

  DocumentReference<Map<String, dynamic>> billRef(String sessionId, String recordId) =>
      db.collection(kLoadingBillsCollection).doc(loadingBillDocId(sessionId, recordId));

  DocumentReference<Map<String, dynamic>> numberRef(String billNumber) =>
      db.collection(kBillNumbersCollection).doc(billNumberDocId(billNumber));

  // Is this number in the registry for ANOTHER bill? (A number reserved
  // for this same bill at load start is not "taken".)
  Future<bool> numberTakenByOther(String billNumber, {required String billId}) async {
    final reg = await numberRef(billNumber).get();
    return reg.exists && reg.data()?['billId'] != billId;
  }

  // Transaction step, READS ONLY (call it after every other read of the
  // transaction): the next free automatic number after
  // counters/loadingBill_global.value, skipping numbers a typed bill
  // already holds (at most kMaxAutoNumberTries).
  Future<int> _pickNextFreeNumber(Transaction tx) async {
    final counter = await tx.get(db.collection(kCountersCollection).doc(kGlobalBillCounterId));
    var n = (counter.data()?['value'] as num?)?.toInt() ?? 0;
    for (var i = 0; i < kMaxAutoNumberTries; i++) {
      n++;
      if (!(await tx.get(numberRef(formatAutoBillNumber(n)))).exists) return n;
    }
    throw const NoFreeBillNumberException();
  }

  // Load start with the automatic bill number (users/{me}.autoBillNumber
  // ON): ONE transaction takes the next number, writes the counter, the
  // registry doc (bill_numbers/{n}, reserved for the bill this load will
  // get: billId = loading_bills id {sessionId}_{recordId}) and the
  // work_records doc with billNumber = n. Nothing is written if any part
  // fails (offline included: transactions need the server) - the caller
  // shows the error and the supervisor tries again. No loading_bills doc
  // is created here; Print Bill later reuses this number.
  Future<String> startLoadWithAutoBillNumber({
    required DocumentReference recordRef, // daily_sessions/{s}/work_records/{r}
    required String sessionId,
    required String supervisorUid,
    required Map<String, dynamic> Function(String billNumber) recordData,
  }) =>
      _transaction<String>((tx) async {
        final n = await _pickNextFreeNumber(tx);
        final number = formatAutoBillNumber(n);
        tx.set(db.collection(kCountersCollection).doc(kGlobalBillCounterId), {'value': n}, SetOptions(merge: true));
        tx.set(numberRef(number), {
          'billId': loadingBillDocId(sessionId, recordRef.id),
          'supervisorUid': supervisorUid,
          'source': 'auto',
          'createdAt': FieldValue.serverTimestamp(),
          // Links the reservation to the load created in this transaction
          // (the bill does not exist yet).
          'sessionId': sessionId,
          'recordId': recordRef.id,
        });
        tx.set(recordRef, recordData(number));
        return number;
      });

  Future<LoadingBill?> find(String sessionId, String recordId) async {
    final snap = await billRef(sessionId, recordId).get();
    final d = snap.data();
    return d == null ? null : LoadingBill.fromMap(snap.id, d);
  }

  // Other loads' bills that already carry this bill number (for a warning,
  // never a block). Empty when the query isn't allowed or fails.
  Future<List<LoadingBill>> otherBillsWithNumber(
    String billNumber, {
    required String excludeBillId,
  }) async {
    try {
      final q = await db
          .collection(kLoadingBillsCollection)
          .where('billNumber', isEqualTo: billNumber.trim())
          .limit(5)
          .get();
      return [
        for (final d in q.docs)
          if (d.id != excludeBillId) LoadingBill.fromMap(d.id, d.data()),
      ];
    } catch (_) {
      return const [];
    }
  }

  // Creates the bill once (transaction). If a bill already exists for this
  // load it is returned unchanged — never a second bill. `billNumber` is
  // the load's typed billNumber, or the one typed on the bill screen when
  // the load had none (billNumberSource 'record' / 'entered').
  Future<LoadingBill> issue({
    required String sessionId,
    required String recordId,
    required Map<String, dynamic> record,
    required String billNumber,
    required String? loadingSiteId,
    required String loadingSiteName,
    required String supervisorUid,
    required String supervisorName,
    required String companyName,
    String companyPhone = '',
    required String createdByUid,
    DateTime? now,
    // users/{supervisor}.autoBillNumber at issue time: the number comes
    // from counters/loadingBill_global in the SAME transaction as the bill
    // (billNumber is then ignored).
    bool autoNumber = false,
  }) async {
    final number = billNumber.trim();
    if (!autoNumber) {
      final error = validateBillNumber(number);
      if (error != null) throw ArgumentError(error);
    }
    final recordNumber = (record['billNumber'] ?? '').toString().trim();
    final at = now ?? DateTime.now();
    final ref = billRef(sessionId, recordId);
    // Current value at issue time (an Edit after the load started is
    // picked up); the record passed in is the fallback.
    var materialType = billMaterialTypeOf(record);
    try {
      final current = await db
          .collection('daily_sessions').doc(sessionId)
          .collection('work_records').doc(recordId)
          .get();
      final data = current.data();
      if (data != null) materialType = billMaterialTypeOf(data);
    } catch (_) {
      // Keep the passed-in value.
    }
    final counterRef = db.collection(kCountersCollection).doc(kGlobalBillCounterId);
    await _transaction<void>((tx) async {
      // Reads first (Firestore: all reads before any write). A retry runs
      // this again from the top with fresh values; a concurrent bill that
      // took the same counter value or registry number makes Firestore
      // retry, and the retry sees it.
      final existing = await tx.get(ref);
      if (existing.exists) return; // never a second bill, never a 2nd number
      var finalNumber = number;
      var source = number == recordNumber ? 'record' : 'entered';
      var reservedForThisBill = false;
      if (autoNumber) {
        // A typed number may already hold the next one: it is skipped.
        final n = await _pickNextFreeNumber(tx);
        tx.set(counterRef, {'value': n}, SetOptions(merge: true));
        finalNumber = formatAutoBillNumber(n);
        source = 'auto';
      } else {
        final reg = await tx.get(numberRef(finalNumber));
        if (reg.exists) {
          // Reserved for this bill when the load started (automatic
          // number): reuse it, the registry doc stays as it is.
          if (reg.data()?['billId'] != ref.id) throw BillNumberTakenException(finalNumber);
          reservedForThisBill = true;
          source = (reg.data()?['source'] ?? source).toString();
        }
      }
      if (!reservedForThisBill) {
        tx.set(numberRef(finalNumber), {
          'billId': ref.id,
          'supervisorUid': supervisorUid,
          'source': source,
          'createdAt': FieldValue.serverTimestamp(),
        });
      }
      tx.set(ref, {
        'billNumber': finalNumber,
        'billNumberSource': source,
        'billYear': at.year,
        'recordRef': {
          'sessionId': sessionId,
          'recordId': recordId,
          'path': 'daily_sessions/$sessionId/work_records/$recordId',
        },
        'companyName': companyName.trim(),
        'companyPhone': companyPhone.trim(),
        'issuedAt': FieldValue.serverTimestamp(),
        'lorryNumber': (record['truckNumber'] ?? '').toString(),
        // The load's type (work_records.category), copied as is.
        'materialType': materialType,
        'loadingSiteId': loadingSiteId,
        'loadingSiteName': loadingSiteName,
        'unloadingSiteId': record['unloadingSiteId'] as String?,
        'unloadingSiteName': (record['unloadingSiteName'] ?? '').toString(),
        'supervisorUid': supervisorUid,
        'supervisorName': supervisorName,
        'printCount': 0,
        'createdByUid': createdByUid,
      });
    });
    final snap = await ref.get();
    return LoadingBill.fromMap(snap.id, snap.data()!);
  }

  // After a SUCCESSFUL print only. One batch: the printCount update and a
  // new immutable copy of exactly what was printed
  // (loading_bills/{billId}/prints/{auto id}).
  Future<void> recordPrint(
    LoadingBill bill, {
    required String uid,
    required String name,
    required List<BillLine> lines,
    required int charsPerLine,
    required String via, // 'bluetooth' | 'browser'
    String? materialType, // what was printed (old bills: the load's type)
    // settings/loadingBillPrint.settingsVersion used (0 = defaults).
    int settingsVersion = 0,
  }) {
    final billRef = db.collection(kLoadingBillsCollection).doc(bill.id);
    final batch = db.batch();
    batch.update(billRef, {
      'printCount': FieldValue.increment(1),
      'lastPrintedAt': FieldValue.serverTimestamp(),
      'lastPrintedByUid': uid,
      'lastPrintedByName': name,
    });
    batch.set(billRef.collection(kBillPrintsCollection).doc(), {
      'billId': bill.id,
      'billNumber': bill.billNumber,
      'companyName': bill.companyName,
      'companyPhone': bill.companyPhone ?? '',
      'issuedAt': bill.issuedAt == null ? null : Timestamp.fromDate(bill.issuedAt!),
      'lorryNumber': bill.lorryNumber,
      'loadingSiteName': bill.loadingSiteName,
      'unloadingSiteName': bill.unloadingSiteName,
      'supervisorUid': bill.supervisorUid,
      'supervisorName': bill.supervisorName,
      'materialType': materialType ?? bill.materialType,
      'printNumber': bill.printCount + 1,
      'printedAt': FieldValue.serverTimestamp(),
      'printedByUid': uid,
      'printedByName': name,
      'via': via,
      'charsPerLine': charsPerLine,
      'settingsVersion': settingsVersion,
      'lines': billLinesToMaps(lines),
    });
    return batch.commit();
  }

  // Company changed after the bill was saved/printed. Only these fields
  // change; printCount and everything else stay as they are. The next print
  // and every reprint use the new company.
  Future<void> changeCompany(
    String billId, {
    required String companyName,
    required String companyPhone,
    required String previousCompanyName,
    required String uid,
    required String name,
  }) =>
      db.collection(kLoadingBillsCollection).doc(billId).update({
        'companyName': companyName.trim(),
        'companyPhone': companyPhone.trim(),
        'previousCompanyName': previousCompanyName,
        'companyChangedAt': FieldValue.serverTimestamp(),
        'companyChangedByUid': uid,
        'companyChangedByName': name,
      });
}

// ------------------------------------------------------------- web / PDF

// Box characters have no Courier glyph: the PDF shows them as ASCII.
String pdfFrameText(String t) => t
    .replaceAll(RegExp('[┌┐└┘]'), '+')
    .replaceAll('─', '-')
    .replaceAll('│', '|');

// `border`: a simple box around the bill (web/PDF print of a bill; the
// lines are then laid out without the printer frame).
Future<Uint8List> buildBillPdf(List<BillLine> lines, PrinterSettings s, {bool border = false}) async {
  final pageWidth = 58 * PdfPageFormat.mm;
  final margin = 3 * PdfPageFormat.mm;
  final pad = border ? 1.5 * PdfPageFormat.mm : 0.0;
  final textWidth = pageWidth - 2 * margin - 2 * pad - (border ? 2 : 0);
  // Courier glyphs are 0.6 em wide: size so charsPerLine fits exactly.
  final fontSize = textWidth / (s.charsPerLine * 0.6);
  final doc = pw.Document();
  final column = pw.Column(
    crossAxisAlignment: pw.CrossAxisAlignment.stretch,
    children: [
      for (final l in lines)
        pw.Text(
          l.framed
              ? pdfFrameText('${l.frameLeft}${l.text}${l.frameRight}')
              : (l.text.isEmpty ? ' ' : l.text),
          textAlign: l.align == kAlignCenter && !l.framed ? pw.TextAlign.center : pw.TextAlign.left,
          style: pw.TextStyle(
            font: l.bold ? pw.Font.courierBold() : pw.Font.courier(),
            fontSize: l.doubleHeight ? fontSize * 1.4 : fontSize,
            letterSpacing: l.doubleWidth ? fontSize * 0.6 : null,
          ),
        ),
    ],
  );
  doc.addPage(
    pw.Page(
      pageFormat: PdfPageFormat(pageWidth, double.infinity, marginAll: margin),
      build: (_) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          if (border)
            pw.Container(
              padding: pw.EdgeInsets.all(pad),
              decoration: pw.BoxDecoration(border: pw.Border.all(width: 1)),
              child: column,
            )
          else
            column,
          pw.SizedBox(height: 4 * fontSize),
        ],
      ),
    ),
  );
  return doc.save();
}

// Test seam: replaces Printing.layoutPdf (null in production).
@visibleForTesting
Future<bool> Function(Uint8List pdf)? webPrintOverride;

Future<bool> printPdfViaBrowser(Uint8List pdf, String name) {
  final o = webPrintOverride;
  if (o != null) return o(pdf);
  return Printing.layoutPdf(
    name: name,
    format: PdfPageFormat(58 * PdfPageFormat.mm, double.infinity),
    onLayout: (_) async => pdf,
  );
}

// ------------------------------------------------------------ bill screen

class LoadingBillScreen extends StatefulWidget {
  final String sessionId;
  final String recordId;
  final Map<String, dynamic> record;
  final String? loadingSiteId;
  final String loadingSiteName;
  final String supervisorName;
  // Test seams; production passes none.
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final bool? isWebOverride;
  final ReceiptPrinter? printerOverride;
  final Future<PrinterSettings> Function()? settingsLoader;
  final Future<void> Function(PrinterSettings)? settingsSaver;

  const LoadingBillScreen({
    super.key,
    required this.sessionId,
    required this.recordId,
    required this.record,
    required this.loadingSiteId,
    required this.loadingSiteName,
    required this.supervisorName,
    this.firestoreOverride,
    this.currentUidOverride,
    this.isWebOverride,
    this.printerOverride,
    this.settingsLoader,
    this.settingsSaver,
  });

  @override
  State<LoadingBillScreen> createState() => _LoadingBillScreenState();
}

class _LoadingBillScreenState extends State<LoadingBillScreen> {
  FirebaseFirestore get _db => widget.firestoreOverride ?? FirebaseFirestore.instance;
  late final LoadingBillService _service = LoadingBillService(_db);
  late final ReceiptPrinter _printer = widget.printerOverride ?? defaultReceiptPrinter();
  bool get _isWeb => widget.isWebOverride ?? kIsWeb;
  bool get _bluetooth => !_isWeb && _printer.isSupported;
  String? get _uid => widget.currentUidOverride ?? FirebaseAuth.instance.currentUser?.uid;
  String get _billId => loadingBillDocId(widget.sessionId, widget.recordId);
  String get _recordBillNumber => (widget.record['billNumber'] ?? '').toString().trim();

  final _billNumberController = TextEditingController();
  // "Company on bill" (remembered on the phone; default (a)).
  BillCompanyChoice _company = const BillCompanyChoice();
  final _customNameController = TextEditingController();
  final _customPhoneController = TextEditingController();
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _info;
  LoadingBill? _bill;
  PrinterSettings _settings = const PrinterSettings();
  String? _viewerRole;
  String _viewerName = '';
  String? _sessionSupervisorUid;
  // The last Bluetooth print failed (or no printer was picked): the error
  // banner shows "Retry" and "Change printer".
  bool _printerProblem = false;
  // users/{me}.autoBillNumber (read at open and again when Print is tapped).
  bool _autoNumber = false;
  // "Company on bill" for an already saved bill (editable after printing).
  BillCompanyChoice? _savedEdit;
  final _editNameController = TextEditingController();
  final _editPhoneController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _billNumberController.dispose();
    _customNameController.dispose();
    _customPhoneController.dispose();
    _editNameController.dispose();
    _editPhoneController.dispose();
    super.dispose();
  }

  void _setCompany(BillCompanyChoice c) {
    setState(() => _company = c);
    c.save();
  }

  // The phone's saved settings: only the chosen printer is used from them.
  Future<PrinterSettings> _loadSettings() =>
      (widget.settingsLoader ?? PrinterSettings.load)();

  // What a bill prints with: the central style (settings/loadingBillPrint,
  // read fresh; the phone's cached copy offline; defaults when never saved)
  // + this phone's printer. Read when the screen opens and again at Print.
  int _styleVersion = 0;
  Future<PrinterSettings> _loadPrintSettings() async {
    final st = await loadBillPrintStyle(_db, deviceLoader: _loadSettings);
    _styleVersion = st.version;
    return st.settings;
  }

  // Printer chosen once on this phone (same keys as Printer setup); only
  // the address/name change, every other saved setting is kept.
  Future<void> _savePrinter(PrinterDevice d) async {
    final s = (await _loadSettings()).copyWith(printerAddress: d.address, printerName: d.name);
    await (widget.settingsSaver ?? (PrinterSettings x) => x.save())(s);
    if (mounted) setState(() => _settings = _settings.copyWith(printerAddress: d.address, printerName: d.name));
  }

  // The paired devices (same list as Printer setup). Null = cancelled.
  Future<PrinterDevice?> _pickPrinter() async {
    final devices = await _printer.pairedDevices();
    if (!mounted) return null;
    return showDialog<PrinterDevice>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        key: const ValueKey('bill-printer-picker'),
        title: const Text('Choose the printer'),
        content: SizedBox(
          width: 360,
          child: devices.isEmpty
              ? const Text(
                  'No paired Bluetooth devices. Pair "Qsprinter" in Android '
                  'Bluetooth settings first.',
                  key: ValueKey('bill-printer-none-paired'),
                )
              : ListView(
                  shrinkWrap: true,
                  children: [
                    const Text('Chosen once; every bill then prints to it.'),
                    for (final d in devices)
                      ListTile(
                        key: ValueKey('bill-printer-pick-${d.address}'),
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          d.address == _settings.printerAddress
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                        ),
                        title: Text(d.name.isEmpty ? '(no name)' : d.name),
                        subtitle: Text(d.address),
                        onTap: () => Navigator.pop(c, d),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('bill-printer-pick-cancel'),
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  // "Change" on the Printer line: pick and save, no printing.
  Future<void> _changePrinter() async {
    setState(() => _error = null);
    try {
      final d = await _pickPrinter();
      if (d == null) return;
      await _savePrinter(d);
      if (mounted) {
        setState(() {
          _printerProblem = false;
          _info = 'Printer: ${d.name} saved on this phone.';
        });
      }
    } on PrinterException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  // "Change printer" after a failed print: pick, save, then print again.
  Future<void> _changePrinterAndPrint() async {
    try {
      final d = await _pickPrinter();
      if (d == null) return;
      await _savePrinter(d);
    } on PrinterException catch (e) {
      if (mounted) setState(() => _error = '${e.message}\nThe bill is saved; you can print it again.');
      return;
    }
    await _print();
  }

  Future<void> _load() async {
    try {
      final results = await Future.wait([
        _service.find(widget.sessionId, widget.recordId),
        _db.collection('daily_sessions').doc(widget.sessionId).get(),
        if (_uid != null) _db.collection('users').doc(_uid).get(),
        _loadPrintSettings(),
      ]);
      final bill = results[0] as LoadingBill?;
      final choice = await BillCompanyChoice.load();
      _customNameController.text = choice.customName;
      _customPhoneController.text = choice.customPhone;
      final session = (results[1] as DocumentSnapshot).data() as Map<String, dynamic>?;
      final me = _uid != null ? (results[2] as DocumentSnapshot).data() as Map<String, dynamic>? : null;
      if (!mounted) return;
      setState(() {
        _bill = bill;
        _company = choice;
        _sessionSupervisorUid = session?['supervisorUid'] as String?;
        _viewerRole = me?['role'] as String?;
        _viewerName = (me?['name'] ?? '').toString();
        _settings = results.last as PrinterSettings;
        _autoNumber = bill == null && autoBillNumberOn(me);
        _loading = false;
      });
      _resetSavedEdit();
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Could not load the bill: $e';
        });
      }
    }
  }

  bool get _canPrint => canPrintLoadingBill(
    viewerUid: _uid,
    viewerRole: _viewerRole,
    sessionSupervisorUid: _sessionSupervisorUid,
  );
  bool get _canChangeCompany => canChangeBillCompany(
    viewerUid: _uid,
    viewerRole: _viewerRole,
    sessionSupervisorUid: _sessionSupervisorUid,
  );
  bool get _canIssue => canIssueLoadingBill(viewerUid: _uid, sessionSupervisorUid: _sessionSupervisorUid);
  bool get _needsTypedNumber => _bill == null && !_autoNumber && _recordBillNumber.isEmpty;
  String get _numberToIssue =>
      _recordBillNumber.isNotEmpty ? _recordBillNumber : _billNumberController.text.trim();
  String? get _typedNumberError =>
      _needsTypedNumber ? validateBillNumber(_billNumberController.text) : null;

  BillPrintData _previewData() {
    final b = _bill;
    if (b != null) return b.toPrintData(recordForOldBill: widget.record);
    final n = _autoNumber && _recordBillNumber.isEmpty ? 'AUTO' : _numberToIssue;
    final c = _company.resolve(_settings);
    return BillPrintData(
      companyName: c.name,
      companyPhone: c.phone,
      billNumber: n.isEmpty ? '-' : n,
      issuedAt: DateTime.now(),
      lorryNumber: (widget.record['truckNumber'] ?? '').toString(),
      materialType: billMaterialTypeOf(widget.record),
      loadingSiteName: widget.loadingSiteName,
      unloadingSiteName: (widget.record['unloadingSiteName'] ?? '').toString(),
      supervisorName: widget.supervisorName,
    );
  }

  // Warning only: the same bill number already issued for another load.
  Future<bool> _confirmDuplicate(String number) async {
    final others = await _service.otherBillsWithNumber(number, excludeBillId: _billId);
    if (others.isEmpty || !mounted) return true;
    final o = others.first;
    final when = o.issuedAt == null ? '' : ' on ${formatBillDateTime(o.issuedAt!)}';
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        key: const ValueKey('bill-duplicate-warning'),
        title: const Text('Bill number already used'),
        content: Text(
          'Bill No $number was already issued for another load'
          '${o.lorryNumber.isEmpty ? '' : ' (lorry ${o.lorryNumber})'}$when.\n\n'
          'Check the number. Print anyway?',
        ),
        actions: [
          TextButton(
            key: const ValueKey('bill-duplicate-cancel'),
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            key: const ValueKey('bill-duplicate-continue'),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Print anyway'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  // Save first, then print directly.
  Future<void> _issueAndPrint() async {
    // Fresh: the admin may have switched it since the screen opened.
    var auto = _autoNumber;
    try {
      final me = _uid == null ? null : await _db.collection('users').doc(_uid).get();
      auto = autoBillNumberOn(me?.data());
    } catch (_) {
      // Offline: the value read when the screen opened.
    }
    if (!mounted) return;
    if (auto != _autoNumber) setState(() => _autoNumber = auto);
    // The load's own number always wins (typed, or the automatic number
    // given when the load started); a new number only for a load without one.
    auto = auto && _recordBillNumber.isEmpty;
    final number = auto ? '' : _numberToIssue;
    final err = (auto ? null : validateBillNumber(number)) ?? _company.error;
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    if (!auto) {
      // In the registry (a bill issued since it exists): blocked. Only on
      // older bills (no registry doc): the old warning, "Print anyway?".
      var taken = false;
      try {
        taken = await _service.numberTakenByOther(number, billId: _billId);
      } catch (_) {
        // Checked again inside the issue transaction.
      }
      if (!mounted) return;
      if (taken) {
        setState(() => _error = BillNumberTakenException(number).message);
        return;
      }
      if (!await _confirmDuplicate(number) || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      final bill = await _service.issue(
        sessionId: widget.sessionId,
        recordId: widget.recordId,
        record: widget.record,
        billNumber: number,
        loadingSiteId: widget.loadingSiteId,
        loadingSiteName: widget.loadingSiteName,
        supervisorUid: _sessionSupervisorUid ?? _uid!,
        supervisorName: widget.supervisorName,
        companyName: _company.resolve(_settings).name,
        companyPhone: _company.resolve(_settings).phone,
        createdByUid: _uid!,
        autoNumber: auto,
      );
      if (!mounted) return;
      setState(() {
        _bill = bill;
        _info = 'Bill ${bill.billNumber} saved.';
      });
      _resetSavedEdit();
    } on BillNumberTakenException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
      }
      return;
    } on NoFreeBillNumberException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
      }
      return;
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'The bill could not be saved (check the connection): $e';
        });
      }
      return;
    }
    await (_bluetooth ? _print() : _printViaBrowser());
  }

  Future<void> _print() async {
    final bill = _bill;
    if (bill == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    _printerProblem = false;
    try {
      // Every setting is read now, from the phone, for new bills and
      // reprints alike; the bill itself stores no layout.
      _settings = await _loadPrintSettings();
      var address = _settings.printerAddress;
      if (address == null || address.isEmpty) {
        // First print on this phone: choose once, then it is reused.
        final d = await _pickPrinter();
        if (d == null) {
          if (mounted) {
            setState(() {
              _printerProblem = true;
              _error = 'No printer chosen.\nThe bill is saved; you can print it again.';
            });
          }
          return;
        }
        await _savePrinter(d);
        address = d.address;
      }
      final data = bill.toPrintData(recordForOldBill: widget.record);
      await _printer.printBytes(address, buildBillBytes(data, _settings));
      await _afterSuccessfulPrint(bill, billPrintLines(data, _settings), 'bluetooth', data.materialType);
    } on PrinterException catch (e) {
      if (mounted) {
        setState(() {
          _printerProblem = true;
          _error = '${e.message}\nThe bill is saved; you can print it again.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _printerProblem = true;
          _error = 'Printing failed: $e\nThe bill is saved; you can print it again.';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _printViaBrowser() async {
    final bill = _bill;
    if (bill == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      _settings = await _loadPrintSettings();
      // Web/PDF: no printer frame; the PDF draws a simple border instead.
      final data = bill.toPrintData(recordForOldBill: widget.record);
      final lines = buildBillLines(data, _settings.copyWith(frame: FrameStyle.none));
      final pdf = await buildBillPdf(lines, _settings, border: true);
      final ok = await printPdfViaBrowser(pdf, 'Loading bill ${bill.billNumber}');
      if (ok) await _afterSuccessfulPrint(bill, lines, 'browser', data.materialType);
    } catch (e) {
      if (mounted) setState(() => _error = 'Printing failed: $e\nThe bill is saved; you can print it again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // The selector state matching what the bill has saved: (a)/(b) when the
  // name and phone match a profile, otherwise "Other" with the saved text.
  BillCompanyChoice _choiceForBill(LoadingBill b) {
    for (final o in [CompanyOption.a, CompanyOption.b]) {
      final p = BillCompanyChoice.profile(_settings, o);
      if (p.name == b.companyName && p.phone == (b.companyPhone ?? p.phone)) {
        return BillCompanyChoice(option: o, lastProfile: o);
      }
    }
    return BillCompanyChoice(
      option: CompanyOption.custom,
      customName: b.companyName,
      customPhone: b.companyPhone ?? '',
      lastProfile: _company.lastProfile,
    );
  }

  void _setSavedEdit(BillCompanyChoice c, {bool syncFields = false}) {
    if (syncFields) {
      _editNameController.text = c.customName;
      _editPhoneController.text = c.customPhone;
    }
    setState(() => _savedEdit = c);
  }

  void _resetSavedEdit() {
    final b = _bill;
    if (b == null || !mounted) return;
    _setSavedEdit(_choiceForBill(b), syncFields: true);
  }

  // Confirm, then update the saved bill. Cancel changes nothing.
  Future<void> _applyCompanyChange(BillCompanyChoice choice) async {
    final bill = _bill;
    if (bill == null || !_canChangeCompany) return;
    final err = choice.error;
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    final next = choice.resolve(_settings);
    if (next.name == bill.companyName && next.phone == (bill.companyPhone ?? '')) {
      _resetSavedEdit();
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        key: const ValueKey('bill-company-change-confirm'),
        title: const Text('Change company?'),
        content: Text(
          'Change company from ${bill.companyName} to ${next.name}?\n\n'
          'The next print and every reprint will use the new company.',
        ),
        actions: [
          TextButton(
            key: const ValueKey('bill-company-change-cancel'),
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            key: const ValueKey('bill-company-change-ok'),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Change'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (ok != true) {
      _resetSavedEdit();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      try {
        await _service
            .changeCompany(
              bill.id,
              companyName: next.name,
              companyPhone: next.phone,
              previousCompanyName: bill.companyName,
              uid: _uid ?? '',
              name: _viewerName,
            )
            .timeout(const Duration(seconds: 8));
      } on TimeoutException {
        // Offline: Firestore keeps the write queued and syncs it later.
      }
      if (!mounted) return;
      setState(() {
        _bill = bill.copyWith(companyName: next.name.trim(), companyPhone: next.phone.trim());
        _info = 'Company changed to ${next.name.trim()}.';
      });
      choice.save(); // also the last company used on this phone
      _resetSavedEdit();
    } catch (e) {
      if (mounted) setState(() => _error = 'The company could not be changed (check the connection): $e');
      _resetSavedEdit();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _afterSuccessfulPrint(LoadingBill bill, List<BillLine> lines, String via, String materialType) async {
    if (mounted) {
      setState(() {
        _bill = bill.copyWith(printCount: bill.printCount + 1);
        _info = bill.printCount == 0 ? 'Bill printed.' : 'Reprinted.';
      });
    }
    try {
      await _service
          .recordPrint(
            bill,
            uid: _uid ?? '',
            name: _viewerName,
            lines: lines,
            charsPerLine: _settings.charsPerLine,
            settingsVersion: _styleVersion,
            via: via,
            materialType: materialType,
          )
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      // Offline: Firestore keeps the write queued and syncs it later.
    }
  }

  Future<void> _openSetup() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PrinterSetupScreen(
          printerOverride: widget.printerOverride,
          isWebOverride: widget.isWebOverride,
          settingsLoader: widget.settingsLoader,
          settingsSaver: widget.settingsSaver,
          firestoreOverride: widget.firestoreOverride,
        ),
      ),
    );
    final s = await _loadPrintSettings();
    if (mounted) setState(() => _settings = s);
  }

  @override
  Widget build(BuildContext context) {
    final bill = _bill;
    final printLabel = _bluetooth ? 'Print' : 'Print via browser / PDF';
    return Scaffold(
      appBar: AppBar(
        title: const Text('Loading Bill'),
        actions: [
          IconButton(
            key: const ValueKey('bill-printer-setup'),
            tooltip: 'Printer setup',
            icon: const Icon(Icons.print_outlined),
            onPressed: _openSetup,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_error != null)
                        _Banner(key: const ValueKey('bill-error'), text: _error!, error: true),
                      if (_error != null && _printerProblem && _bluetooth && _bill != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              ElevatedButton.icon(
                                key: const ValueKey('bill-printer-retry'),
                                onPressed: _busy ? null : _print,
                                icon: const Icon(Icons.refresh),
                                label: const Text('Retry'),
                              ),
                              OutlinedButton.icon(
                                key: const ValueKey('bill-printer-error-change'),
                                onPressed: _busy ? null : _changePrinterAndPrint,
                                icon: const Icon(Icons.bluetooth_searching),
                                label: const Text('Change printer'),
                              ),
                            ],
                          ),
                        ),
                      if (_info != null)
                        _Banner(key: const ValueKey('bill-info'), text: _info!, error: false),
                      if (!_bluetooth)
                        const _Banner(
                          key: ValueKey('bill-web-note'),
                          text: 'Bluetooth printing is available in the Android app. '
                              'Here you can print via the browser / PDF (58 mm).',
                          error: false,
                        ),
                      if (bill == null && _canIssue && _autoNumber && _recordBillNumber.isEmpty)
                        const _Banner(
                          key: ValueKey('bill-auto-number'),
                          text: 'Bill number: automatic. The system gives the next number '
                              'when the bill is saved; it never changes.',
                          error: false,
                        ),
                      if (_canIssue && _needsTypedNumber) ...[
                        const _Banner(
                          key: ValueKey('bill-no-number'),
                          text: 'This load has no bill number. Type the bill number '
                              'first; it is saved with this bill only.',
                          error: true,
                        ),
                        TextField(
                          key: const ValueKey('bill-number-field'),
                          controller: _billNumberController,
                          textCapitalization: TextCapitalization.characters,
                          decoration: InputDecoration(
                            labelText: 'Bill number',
                            errorText: _billNumberController.text.isEmpty ? null : _typedNumberError,
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (bill == null && _canIssue) ..._companySelector(),
                      if (bill != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            'Company on bill: ${bill.companyName}'
                            '${(bill.companyPhone ?? '').isEmpty ? '' : '  TEL: ${bill.companyPhone}'}',
                            key: const ValueKey('bill-company-saved'),
                          ),
                        ),
                      if (bill != null && _canChangeCompany) ..._savedCompanyEditor(bill),
                      if (_bluetooth && _canPrint)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Printer: ${(_settings.printerAddress ?? '').isEmpty ? 'not chosen yet' : ((_settings.printerName ?? '').isEmpty ? _settings.printerAddress : _settings.printerName)}',
                                  key: const ValueKey('bill-printer-line'),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              TextButton(
                                key: const ValueKey('bill-printer-change'),
                                onPressed: _busy ? null : _changePrinter,
                                child: const Text('Change'),
                              ),
                            ],
                          ),
                        ),
                      BillPreview(
                        lines: _bluetooth
                            ? billPrintLines(_previewData(), _settings)
                            : buildBillLines(_previewData(), _settings.copyWith(frame: FrameStyle.none)),
                      ),
                      const SizedBox(height: 12),
                      if (!_canPrint)
                        const Text('You cannot print this bill.', key: ValueKey('bill-no-access'))
                      else if (bill == null && !_canIssue)
                        const Text(
                          'No bill has been issued for this load yet. Only the '
                          'loading supervisor can issue it.',
                          key: ValueKey('bill-not-issued'),
                        )
                      else
                        Align(
                          alignment: Alignment.centerLeft,
                          child: ElevatedButton.icon(
                            key: const ValueKey('bill-print'),
                            onPressed: _busy || (bill == null && (_typedNumberError != null || _company.error != null))
                                ? null
                                : (bill == null
                                      ? _issueAndPrint
                                      : (_bluetooth ? _print : _printViaBrowser)),
                            icon: Icon(_bluetooth ? Icons.print : Icons.picture_as_pdf_outlined),
                            label: Text(
                              bill != null && bill.printCount > 0 && _bluetooth ? 'Reprint' : printLabel,
                            ),
                          ),
                        ),
                      if (_busy)
                        const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: LinearProgressIndicator(),
                        ),
                      if (bill != null) ...[
                        const SizedBox(height: 16),
                        Text('Printed ${bill.printCount} time(s).', key: const ValueKey('bill-print-count')),
                      ],
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}

extension on _LoadingBillScreenState {
  // Saved bill: the same three choices; (a)/(b) ask to confirm at once,
  // "Other" asks after typing the name and tapping "Change company".
  List<Widget> _savedCompanyEditor(LoadingBill bill) {
    final c = _savedEdit ?? _choiceForBill(bill);
    String label(CompanyOption o) => BillCompanyChoice.profile(_settings, o).name;
    return [
      Row(
        children: [
          const Text('Change company:  '),
          Expanded(
            child: DropdownButton<CompanyOption>(
              key: const ValueKey('bill-company-edit'),
              isExpanded: true,
              value: c.option,
              items: [
                for (final o in [CompanyOption.a, CompanyOption.b])
                  DropdownMenuItem(value: o, child: Text(label(o), overflow: TextOverflow.ellipsis)),
                const DropdownMenuItem(value: CompanyOption.custom, child: Text('Other (type a name)')),
              ],
              onChanged: _busy
                  ? null
                  : (v) {
                      if (v == null) return;
                      final next = c.copyWith(option: v);
                      _setSavedEdit(next, syncFields: true);
                      if (v != CompanyOption.custom) _applyCompanyChange(next);
                    },
            ),
          ),
        ],
      ),
      if (c.option == CompanyOption.custom) ...[
        TextField(
          key: const ValueKey('bill-company-edit-name'),
          controller: _editNameController,
          textCapitalization: TextCapitalization.characters,
          decoration: InputDecoration(
            labelText: 'Company name',
            helperText: 'English letters only, at most $kMaxCompanyNameLength characters.',
            errorText: validateCompanyName(c.customName),
          ),
          onChanged: (v) => _setSavedEdit(c.copyWith(customName: v)),
        ),
        TextField(
          key: const ValueKey('bill-company-edit-phone'),
          controller: _editPhoneController,
          keyboardType: TextInputType.phone,
          decoration: InputDecoration(
            labelText: 'Phone (optional)',
            helperText: 'Empty = TEL of ${label(c.lastProfile)}',
            errorText: validateCompanyPhone(c.customPhone),
          ),
          onChanged: (v) => _setSavedEdit(c.copyWith(customPhone: v)),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(
            key: const ValueKey('bill-company-apply'),
            onPressed: _busy || c.error != null ? null : () => _applyCompanyChange(c),
            child: const Text('Change company'),
          ),
        ),
      ],
      const SizedBox(height: 12),
    ];
  }

  List<Widget> _companySelector() {
    final c = _company;
    String label(CompanyOption o) => BillCompanyChoice.profile(_settings, o).name;
    return [
      Row(
        children: [
          const Text('Company on bill:  '),
          Expanded(
            child: DropdownButton<CompanyOption>(
              key: const ValueKey('bill-company'),
              isExpanded: true,
              value: c.option,
              items: [
                for (final o in [CompanyOption.a, CompanyOption.b])
                  DropdownMenuItem(value: o, child: Text(label(o), overflow: TextOverflow.ellipsis)),
                const DropdownMenuItem(value: CompanyOption.custom, child: Text('Other (type a name)')),
              ],
              onChanged: (v) => _setCompany(c.copyWith(option: v)),
            ),
          ),
        ],
      ),
      if (c.option == CompanyOption.custom) ...[
        TextField(
          key: const ValueKey('bill-company-custom-name'),
          controller: _customNameController,
          textCapitalization: TextCapitalization.characters,
          decoration: InputDecoration(
            labelText: 'Company name',
            helperText: 'English letters only, at most $kMaxCompanyNameLength characters.',
            errorText: validateCompanyName(c.customName),
          ),
          onChanged: (v) => _setCompany(c.copyWith(customName: v)),
        ),
        TextField(
          key: const ValueKey('bill-company-custom-phone'),
          controller: _customPhoneController,
          keyboardType: TextInputType.phone,
          decoration: InputDecoration(
            labelText: 'Phone (optional)',
            helperText: 'Empty = TEL of ${label(c.lastProfile)}',
            errorText: validateCompanyPhone(c.customPhone),
          ),
          onChanged: (v) => _setCompany(c.copyWith(customPhone: v)),
        ),
      ],
      const SizedBox(height: 12),
    ];
  }
}

// The load was NOT created (automatic bill number): what to tell the
// supervisor. Nothing was saved, so trying again is safe.
String autoBillStartErrorText(Object e) {
  if (e is NoFreeBillNumberException) return 'The load was NOT started. ${e.message}';
  final offline = e is FirebaseException && (e.code == 'unavailable' || e.code == 'deadline-exceeded');
  return offline
      ? 'The load was NOT started: the automatic bill number needs the internet. '
            'Check the connection and try again.'
      : 'The load was NOT started (no bill number could be given): $e. Try again.';
}

// "Bill number is automatic" (Start New Work and the QR flow, when the
// supervisor's users/{uid}.autoBillNumber is ON).
class AutoBillNumberNote extends StatelessWidget {
  const AutoBillNumberNote({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.blue.shade200),
      ),
      child: const Row(
        children: [
          Icon(Icons.pin, size: 18, color: Colors.blue),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              'Bill number is automatic. The next number (0001, 0002 ...) '
              'is given when the load is saved.',
            ),
          ),
        ],
      ),
    );
  }
}

// True when this load's bill number was given automatically: its
// bill_numbers/{number} registry doc says source 'auto' and belongs to
// this load's bill (billId == sessionId_recordId). Typed numbers (source
// 'record' / 'entered', or no registry doc) -> false. Read only.
Future<bool> isAutoReservedBillNumber(
  FirebaseFirestore db, {
  required String billNumber,
  required String sessionId,
  required String recordId,
}) async {
  final n = billNumber.trim();
  if (n.isEmpty || sessionId.isEmpty || recordId.isEmpty) return false;
  final reg = await db.collection(kBillNumbersCollection).doc(billNumberDocId(n)).get();
  final d = reg.data();
  return d != null && d['source'] == 'auto' && d['billId'] == loadingBillDocId(sessionId, recordId);
}

// The "Bill Number" field of the record Edit dialogs (Transport Record,
// Driver Salary, Transport Summary, Site Reports). A load whose number was
// given automatically is read-only (lock + "Automatic number"); typed
// numbers stay editable. Only work_records docs
// (daily_sessions/{s}/work_records/{r}) are checked; anything else (manual
// site reports) is a plain editable field. Read-only while checking; if
// the check fails the field stays editable as before.
class BillNumberEditField extends StatefulWidget {
  final TextEditingController controller;
  final DocumentReference ref;
  const BillNumberEditField({super.key, required this.controller, required this.ref});

  @override
  State<BillNumberEditField> createState() => _BillNumberEditFieldState();
}

class _BillNumberEditFieldState extends State<BillNumberEditField> {
  bool _checking = false;
  bool _locked = false;

  @override
  void initState() {
    super.initState();
    final ref = widget.ref;
    final session = ref.parent.parent;
    if (ref.parent.id != 'work_records' || session == null || widget.controller.text.trim().isEmpty) return;
    _checking = true;
    isAutoReservedBillNumber(
      ref.firestore,
      billNumber: widget.controller.text,
      sessionId: session.id,
      recordId: ref.id,
    ).then((auto) {
      if (mounted) {
        setState(() {
          _locked = auto;
          _checking = false;
        });
      }
    }, onError: (Object _) {
      if (mounted) setState(() => _checking = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      key: const ValueKey('edit-bill-number'),
      controller: widget.controller,
      readOnly: _locked || _checking,
      decoration: InputDecoration(
        labelText: 'Bill Number',
        helperText: _locked ? 'Automatic number' : null,
        suffixIcon: _locked
            ? const Tooltip(
                message: 'Automatic number (cannot be changed)',
                child: Icon(Icons.lock, size: 18, key: ValueKey('edit-bill-number-lock')),
              )
            : _checking
                ? const Padding(
                    padding: EdgeInsets.all(14),
                    child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : null,
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  final String text;
  final bool error;
  const _Banner({super.key, required this.text, required this.error});
  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: error ? Colors.red.shade50 : Colors.blue.shade50,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: error ? Colors.red.shade200 : Colors.blue.shade100),
    ),
    child: Text(text, style: TextStyle(color: error ? Colors.red.shade900 : Colors.blue.shade900)),
  );
}

// A GBK box character prints 2 columns wide: shown as 2 monospace
// characters so the on-screen frame lines up like the paper.
String previewFrameText(String t, {required bool right}) => t
    .split('')
    .map((ch) => switch (ch) {
          '┌' => '┌─',
          '┐' => '─┐',
          '└' => '└─',
          '┘' => '─┘',
          '─' => '──',
          '│' => right ? ' │' : '│ ',
          _ => ch,
        })
    .join();

// On-screen copy of the paper (monospace, same lines as the printer gets).
class BillPreview extends StatelessWidget {
  final List<BillLine> lines;
  // Light-grey diagonal "PRINTED" over the preview (printed bills, Loading
  // Bills detail). Screen only: never sent to the printer.
  final bool printedWatermark;
  const BillPreview({super.key, required this.lines, this.printedWatermark = false});

  @override
  Widget build(BuildContext context) {
    final paper = _paper();
    if (!printedWatermark) return paper;
    return Stack(
      children: [
        paper,
        Positioned.fill(
          child: IgnorePointer(
            child: ClipRect(
              child: Center(
                child: Transform.rotate(
                  angle: -0.5,
                  child: const FittedBox(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        'PRINTED',
                        key: ValueKey('bill-printed-watermark'),
                        style: TextStyle(
                          fontSize: 64,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 6,
                          color: Color(0x33808080), // grey, 20% opacity
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _paper() {
    return Center(
      child: Container(
        key: const ValueKey('bill-preview'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: Colors.grey.shade400),
          borderRadius: BorderRadius.circular(4),
          boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 4)],
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final l in lines)
                if (l.framed)
                  Text.rich(
                    TextSpan(
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        height: 1.25,
                        color: Colors.black87,
                      ),
                      children: [
                        TextSpan(text: previewFrameText(l.frameLeft, right: false)),
                        TextSpan(
                          text: l.text,
                          style: TextStyle(
                            letterSpacing: l.doubleWidth ? 7 : null,
                            fontWeight: l.bold ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        TextSpan(text: previewFrameText(l.frameRight, right: true)),
                      ],
                    ),
                  )
                else
                  Text(
                    l.text.isEmpty ? ' ' : l.text,
                    textAlign: l.align == kAlignCenter ? TextAlign.center : TextAlign.left,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      height: l.doubleHeight ? 2.0 : 1.25,
                      letterSpacing: l.doubleWidth ? 7 : null,
                      fontWeight: l.bold ? FontWeight.bold : FontWeight.normal,
                      color: Colors.black87,
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------- printer setup

// The phone's printer: choose / change the Bluetooth printer and Test
// print. The print STYLE (characters per line, spacing, fonts, frame,
// companies) is central (settings/loadingBillPrint), edited by admin /
// owner / management in "Bill print style"; Test print here uses it.
class PrinterSetupScreen extends StatefulWidget {
  final ReceiptPrinter? printerOverride;
  final bool? isWebOverride;
  final Future<PrinterSettings> Function()? settingsLoader;
  final Future<void> Function(PrinterSettings)? settingsSaver;
  final FirebaseFirestore? firestoreOverride;
  const PrinterSetupScreen({
    super.key,
    this.printerOverride,
    this.isWebOverride,
    this.settingsLoader,
    this.settingsSaver,
    this.firestoreOverride,
  });

  @override
  State<PrinterSetupScreen> createState() => _PrinterSetupScreenState();
}

class _PrinterSetupScreenState extends State<PrinterSetupScreen> {
  late final ReceiptPrinter _printer = widget.printerOverride ?? defaultReceiptPrinter();
  bool get _bt => !(widget.isWebOverride ?? kIsWeb) && _printer.isSupported;
  FirebaseFirestore get _db => widget.firestoreOverride ?? FirebaseFirestore.instance;

  // The phone's saved settings (only the printer is used) and the central
  // style with this phone's printer.
  PrinterSettings? _device;
  BillPrintStyle? _style;
  List<PrinterDevice>? _devices;
  bool _busy = false;
  String? _error;
  String? _info;
  BillCompanyChoice _choice = const BillCompanyChoice();

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    PrinterSettings device;
    try {
      device = await (widget.settingsLoader ?? PrinterSettings.load)();
    } catch (_) {
      device = const PrinterSettings();
    }
    final style = await BillPrintStyleService(_db).load(device: device);
    BillCompanyChoice choice;
    try {
      choice = await BillCompanyChoice.load();
    } catch (_) {
      choice = const BillCompanyChoice();
    }
    if (!mounted) return;
    setState(() {
      _device = device;
      _style = style;
      _choice = choice;
    });
  }

  // Central style + the printer picked on this screen.
  PrinterSettings get _current =>
      _style!.settings.copyWith(printerAddress: _device!.printerAddress, printerName: _device!.printerName);

  // The company the Test print / preview use: the one chosen on the bill
  // screen (an invalid custom name falls back to profile (a)).
  BillCompany get _testCompany => _choice.error == null && _choice.resolve(_current).name.isNotEmpty
      ? _choice.resolve(_current)
      : BillCompanyChoice.profile(_current, CompanyOption.a);

  // Saves the chosen printer on this phone (the style fields stored with it
  // locally are no longer used).
  Future<void> _save() async {
    await (widget.settingsSaver ?? (PrinterSettings x) => x.save())(_device!);
  }

  Future<void> _run(Future<void> Function() job, String ok) async {
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      await job();
      if (mounted) setState(() => _info = ok);
    } on PrinterException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _findPrinters() => _run(() async {
    final list = await _printer.pairedDevices();
    if (mounted) setState(() => _devices = list);
  }, 'Paired devices loaded.');

  Future<void> _testPrint() => _run(() async {
    // Latest central style at the moment of printing.
    final fresh = await BillPrintStyleService(_db).load(device: _device);
    if (mounted) setState(() => _style = fresh);
    final company = _testCompany;
    final s = _current;
    if (_bt) {
      await _save();
      if (s.printerAddress == null) throw const PrinterException(PrinterErrorKind.noPrinterChosen);
      await _printer.printBytes(s.printerAddress!, buildTestPrintBytes(s, company: company));
    } else {
      final pdf = await buildBillPdf(buildTestPrintLines(s, company: company), s);
      await printPdfViaBrowser(pdf, 'Test print');
    }
  }, 'Test print sent.');

  @override
  Widget build(BuildContext context) {
    final device = _device;
    final style = _style;
    return Scaffold(
      appBar: AppBar(title: const Text('Printer setup')),
      body: device == null || style == null
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_error != null) _Banner(key: const ValueKey('setup-error'), text: _error!, error: true),
                      if (_info != null) _Banner(key: const ValueKey('setup-info'), text: _info!, error: false),
                      Text('Printer', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 4),
                      if (!_bt)
                        const Text(
                          'Bluetooth printing is available in the Android app only.',
                          key: ValueKey('setup-no-bluetooth'),
                        )
                      else ...[
                        Text(
                          device.printerAddress == null
                              ? 'No printer chosen. Pair "Qsprinter" in Android Bluetooth '
                                    'settings first. The app asks for the "Nearby devices" '
                                    'permission to talk to it.'
                              : 'Chosen: ${device.printerName ?? ''} (${device.printerAddress})',
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlinedButton.icon(
                            key: const ValueKey('printer-refresh'),
                            onPressed: _busy ? null : _findPrinters,
                            icon: const Icon(Icons.bluetooth_searching),
                            label: const Text('Show paired printers'),
                          ),
                        ),
                        for (final d in _devices ?? const <PrinterDevice>[])
                          ListTile(
                            key: ValueKey('printer-device-${d.address}'),
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(
                              device.printerAddress == d.address
                                  ? Icons.radio_button_checked
                                  : Icons.radio_button_unchecked,
                            ),
                            title: Text(d.name.isEmpty ? '(no name)' : d.name),
                            subtitle: Text(d.address),
                            onTap: () => setState(
                              () => _device = device.copyWith(printerAddress: d.address, printerName: d.name),
                            ),
                          ),
                        if (_devices != null && _devices!.isEmpty)
                          const Text('No paired Bluetooth devices.'),
                      ],
                      const SizedBox(height: 12),
                      Text(
                        'The print style (paper width, spacing, fonts, frame, companies) is set centrally '
                        'by admin / management in "Bill print style"'
                        '${style.version > 0 ? ' (version ${style.version})' : ' (default style)'}.'
                        '${style.fromCache ? ' Offline: using the last style this phone received.' : ''}',
                        key: const ValueKey('setup-central-note'),
                        style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          if (_bt)
                            ElevatedButton(
                              key: const ValueKey('printer-save'),
                              onPressed: _busy ? null : () => _run(_save, 'Printer saved.'),
                              child: const Text('Save printer'),
                            ),
                          OutlinedButton(
                            key: const ValueKey('printer-test'),
                            onPressed: _busy ? null : _testPrint,
                            child: const Text('Test print'),
                          ),
                        ],
                      ),
                      if (_busy)
                        const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: LinearProgressIndicator(),
                        ),
                      const SizedBox(height: 12),
                      Text('Preview', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      BillPreview(lines: billPrintLines(sampleBill(_testCompany), _current)),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}

// Entry point on a supervisor's load row. Opens the bill screen.
class PrintLoadBillButton extends StatelessWidget {
  final String sessionId;
  final String recordId;
  final Map<String, dynamic> record;
  final String? loadingSiteId;
  final String loadingSiteName;
  final String supervisorName;
  const PrintLoadBillButton({
    super.key,
    required this.sessionId,
    required this.recordId,
    required this.record,
    required this.loadingSiteId,
    required this.loadingSiteName,
    required this.supervisorName,
  });

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      key: ValueKey('print-bill-$recordId'),
      icon: const Icon(Icons.receipt_long, size: 18),
      label: const Text('Print Bill'),
      onPressed: () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => LoadingBillScreen(
            sessionId: sessionId,
            recordId: recordId,
            record: record,
            loadingSiteId: loadingSiteId,
            loadingSiteName: loadingSiteName,
            supervisorName: supervisorName,
          ),
        ),
      ),
    ),
  );
}
