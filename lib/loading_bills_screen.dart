// Loading Bills: every saved bill with its printed copies.
//
// Who sees what:
//   admin / owner — all bills; Reprint on Android only. (The automatic
//                    bill number is per supervisor, in Manage Users.)
//   management    — all bills, view only (no switch, no reprint).
//   supervisor    — own bills only (supervisorUid == me), view only.
//   anyone else   — no access.
// Reads only: loading_bills (+ /prints), users/{me}. No writes.
//
// Every issued bill is listed, printed or not, with a PRINTED xN /
// NOT PRINTED chip. Download PNG (rows + detail): the copy as printed
// (bill_png.dart), saved with file_picker's saveFile like the table PNG
// export (browser download on web, "Save as" on Android).
//
// Bill number search: contains, case-insensitive, 1 finds 0001. While a
// number is typed the date range is ignored and admin / management also
// look the number up across ALL dates on the server (see _lookupNumber;
// fieldOverride work_records.billNumber in firestore.indexes.json). The
// list filters at once; the server lookup waits 0.4 s after the last
// keystroke (kNumberSearchDebounce); Search / Clear look up at once.
// Supervisors already load all their own bills.
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:file_picker/file_picker.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'bill_png.dart';
import 'bill_print_style.dart';
import 'loading_bill.dart';
import 'receipt_printer.dart';

// Saves PNG bytes under a file name; false = not saved (cancelled).
typedef BillPngSaver = Future<bool> Function(String fileName, Uint8List bytes);

// The project's existing download route (table_export.dart exportTablePng):
// browser download on web, the system "Save as" on Android.
Future<bool> saveBillPngWithFilePicker(String fileName, Uint8List bytes) async {
  final path = await FilePicker.saveFile(
    fileName: fileName,
    bytes: bytes,
    mimeType: 'image/png',
    dialogTitle: 'Save bill PNG',
  );
  // Web downloads return no path; Android returns null when cancelled.
  return kIsWeb || path != null;
}

// Download PNG: admin / owner and management (all bills), supervisors
// (the list only holds their own bills). Nobody else.
bool canDownloadBillPng(LoadingBillsViewer v) => v != LoadingBillsViewer.none;

// Bill number search: contains, case-insensitive; digits also compare as
// numbers (1 finds 0001, 01 finds 1).
bool billNumberMatches(String number, String query) {
  final q = query.trim().toUpperCase();
  if (q.isEmpty) return true;
  final n = number.trim().toUpperCase();
  if (n.contains(q)) return true;
  final qi = RegExp(r'^\d+$').hasMatch(q) ? int.tryParse(q) : null;
  final ni = RegExp(r'^\d+$').hasMatch(n) ? int.tryParse(n) : null;
  return qi != null && qi == ni;
}

// Exact spellings to look up on the server for a typed number (whereIn,
// at most 10): as typed, upper / lower case, and for digits the plain
// number and the 4-digit automatic form (1 -> 1, 0001).
List<String> billNumberLookupCandidates(String query) {
  final t = query.trim();
  if (t.isEmpty) return const [];
  final out = <String>{t, t.toUpperCase(), t.toLowerCase()};
  if (RegExp(r'^\d+$').hasMatch(t)) {
    final n = int.parse(t);
    out.add('$n');
    out.add(formatAutoBillNumber(n));
  }
  return out.take(10).toList();
}

enum LoadingBillsViewer { adminOrOwner, management, supervisor, none }

LoadingBillsViewer loadingBillsViewerFor(String? role) => switch (role) {
  'admin' || 'owner' => LoadingBillsViewer.adminOrOwner,
  'management' => LoadingBillsViewer.management,
  'supervisor' => LoadingBillsViewer.supervisor,
  _ => LoadingBillsViewer.none,
};

// Reprint from the list: admin / owner on the Android app only (web and
// management are view only).
bool canReprintFromBillsList(LoadingBillsViewer v, {required bool isWeb}) =>
    v == LoadingBillsViewer.adminOrOwner && !isWeb;

// Makes and saves a bill's PNG; returns the file name, or null when the
// save was cancelled. `copy` = a print copy's data (the detail's picked
// print); none -> the latest saved copy of a printed bill. Printer
// settings are only read when the lines must be rebuilt from the bill.
Future<String?> downloadBillPng({
  required FirebaseFirestore db,
  required LoadingBill bill,
  Map<String, dynamic>? copy,
  Future<PrinterSettings> Function()? settingsLoader,
  BillPngSaver? saver,
}) async {
  var c = copy;
  if (c == null && bill.printCount >= 1) {
    final latest = await db
        .collection(kLoadingBillsCollection)
        .doc(bill.id)
        .collection(kBillPrintsCollection)
        .orderBy('printNumber', descending: true)
        .limit(1)
        .get();
    c = latest.docs.firstOrNull?.data();
    if (c != null && c['lines'] is! List) c = null;
  }
  final needsSettings = c == null || bill.printCount < 1 || c['charsPerLine'] == null;
  final settings = needsSettings
      ? await (settingsLoader ?? () async => (await loadBillPrintStyle(db)).settings)()
      : const PrinterSettings();
  final src = billPngSource(bill, copy: c, settings: settings);
  final ok = await (saver ?? saveBillPngWithFilePicker)(src.fileName, src.render());
  return ok ? src.fileName : null;
}

// PRINTED xN / NOT PRINTED.
class BillPrintStatusChip extends StatelessWidget {
  final int printCount;
  const BillPrintStatusChip({super.key, required this.printCount});

  @override
  Widget build(BuildContext context) {
    final printed = printCount >= 1;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: printed ? Colors.green.shade50 : Colors.orange.shade50,
        border: Border.all(color: printed ? Colors.green.shade400 : Colors.orange.shade400),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        printed ? 'PRINTED x$printCount' : 'NOT PRINTED',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: printed ? Colors.green.shade800 : Colors.orange.shade900,
        ),
      ),
    );
  }
}

class LoadingBillsFilter {
  final DateTime from; // inclusive, start of day
  final DateTime to; // inclusive, the whole day
  final String? supervisorName;
  final String? siteName;
  final String lorry;
  final String billNumber;
  const LoadingBillsFilter({
    required this.from,
    required this.to,
    this.supervisorName,
    this.siteName,
    this.lorry = '',
    this.billNumber = '',
  });

  DateTime get toExclusive => DateTime(to.year, to.month, to.day + 1);

  // A typed bill number searches all dates (the date range is ignored).
  bool get searchesAllDates => billNumber.trim().isNotEmpty;

  bool matches(LoadingBill b) => _matches(b, b.issuedAt);

  // One row (load and / or bill): the date is the load's date (the server
  // range is on work_records.date), the bill's issuedAt for a bill whose
  // load is not loaded.
  bool matchesRow(LoadingBillRow r) => _matches(r.display, r.at);

  bool _matches(LoadingBill b, DateTime? at) {
    if (!searchesAllDates && at != null && (at.isBefore(from) || !at.isBefore(toExclusive))) return false;
    if (supervisorName != null && b.supervisorName != supervisorName) return false;
    if (siteName != null && b.loadingSiteName != siteName) return false;
    final l = lorry.trim().toUpperCase();
    if (l.isNotEmpty && !b.lorryNumber.toUpperCase().contains(l)) return false;
    if (!billNumberMatches(b.billNumber, billNumber)) return false;
    return true;
  }
}

// Newest first; bills still waiting for the server time go on top.
List<LoadingBill> filterLoadingBills(Iterable<LoadingBill> all, LoadingBillsFilter f) {
  final out = all.where(f.matches).toList();
  out.sort((a, b) {
    final x = a.issuedAt, y = b.issuedAt;
    if (x == null && y == null) return 0;
    if (x == null) return -1;
    if (y == null) return 1;
    return y.compareTo(x);
  });
  return out;
}

// ------------------------------------------------ rows: loads + bills
// The list is built from the LOADS (work_records with isLoadingCategory)
// merged with loading_bills by id {sessionId}_{recordId}: a bill doc only
// exists once Print was tapped, so unprinted loads have none.

typedef LoadDoc = ({String sessionId, String recordId, Map<String, dynamic> data, String? supervisorUid});

enum LoadingBillsStatus { all, printed, notPrinted }

class LoadingBillRow {
  final String sessionId;
  final String recordId;
  final Map<String, dynamic>? load; // null = bill whose load is not loaded
  final LoadingBill? bill; // null = never printed (no bill doc)
  final String? supervisorUid; // from the session (supervisor view)
  // The company that would print (this phone's "Company on bill").
  final BillCompany defaultCompany;
  const LoadingBillRow({
    required this.sessionId,
    required this.recordId,
    this.load,
    this.bill,
    this.supervisorUid,
    required this.defaultCompany,
  });

  String get id => bill?.id ?? loadingBillDocId(sessionId, recordId);
  int get printCount => bill?.printCount ?? 0;
  bool get printed => printCount >= 1;
  String get billNumber {
    final n = (bill?.billNumber ?? '').trim();
    return n.isNotEmpty ? n : (load?['billNumber'] ?? '').toString().trim();
  }

  bool get hasNumber => billNumber.isNotEmpty;

  // When the load was made (loadStartedAt, createdAt, else its date).
  DateTime? get loadTime {
    final d = load;
    if (d == null) return null;
    for (final k in ['loadStartedAt', 'createdAt']) {
      final v = d[k];
      if (v is Timestamp) return v.toDate();
    }
    return DateTime.tryParse((d['date'] ?? '').toString());
  }

  DateTime? get at => load != null ? loadTime : bill?.issuedAt;

  // The bill doc, or the bill as it would print, built from the load in
  // memory (nothing is written): number, lorry, sites, supervisor, type,
  // the default company, the load time.
  LoadingBill get display => bill ?? draftBill;

  LoadingBill get draftBill {
    final d = load ?? const <String, dynamic>{};
    return LoadingBill(
      id: id,
      billNumber: billNumber,
      billYear: loadTime?.year ?? 0,
      sessionId: sessionId,
      recordId: recordId,
      companyName: defaultCompany.name,
      companyPhone: defaultCompany.phone,
      issuedAt: loadTime,
      lorryNumber: (d['truckNumber'] ?? '').toString(),
      materialType: billMaterialTypeOf(d),
      loadingSiteId: d['siteId'] as String?,
      loadingSiteName: (d['siteName'] ?? '').toString(),
      unloadingSiteId: d['unloadingSiteId'] as String?,
      unloadingSiteName: (d['unloadingSiteName'] ?? '').toString(),
      supervisorUid: supervisorUid ?? '',
      supervisorName: (d['supervisorName'] ?? '').toString(),
      printCount: 0,
      createdByUid: null,
    );
  }
}

// Loads + bills -> one row per id. A bill with no loaded load is a row of
// its own (e.g. printed in the range for a load dated before it).
List<LoadingBillRow> mergeLoadsAndBills(Iterable<LoadDoc> loads, Iterable<LoadingBill> bills, BillCompany company) {
  final byId = {for (final b in bills) b.id: b};
  final out = <String, LoadingBillRow>{};
  for (final l in loads) {
    final id = loadingBillDocId(l.sessionId, l.recordId);
    out[id] = LoadingBillRow(
      sessionId: l.sessionId,
      recordId: l.recordId,
      load: l.data,
      bill: byId[id],
      supervisorUid: l.supervisorUid,
      defaultCompany: company,
    );
  }
  for (final b in bills) {
    out.putIfAbsent(
      b.id,
      () => LoadingBillRow(sessionId: b.sessionId, recordId: b.recordId, bill: b, defaultCompany: company),
    );
  }
  return out.values.toList();
}

bool rowMatchesStatus(LoadingBillRow r, LoadingBillsStatus s) => switch (s) {
  LoadingBillsStatus.all => true,
  LoadingBillsStatus.printed => r.printed,
  LoadingBillsStatus.notPrinted => !r.printed,
};

// Rows passing the filters (status aside), newest first.
List<LoadingBillRow> filterLoadingBillRows(Iterable<LoadingBillRow> all, LoadingBillsFilter f) {
  final out = all.where(f.matchesRow).toList();
  out.sort((a, b) {
    final x = a.at, y = b.at;
    if (x == null && y == null) return a.id.compareTo(b.id);
    if (x == null) return -1;
    if (y == null) return 1;
    return y.compareTo(x);
  });
  return out;
}

// A load under daily_sessions (collectionGroup('work_records') also
// matches driver_sessions/*/work_records, which are not loads).
LoadDoc? loadDocOf(DocumentSnapshot<Map<String, dynamic>> d, {String? supervisorUid}) {
  final session = d.reference.parent.parent;
  final data = d.data();
  if (session == null || session.parent.id != 'daily_sessions' || data == null) return null;
  if (data['isLoadingCategory'] != true) return null;
  return (sessionId: session.id, recordId: d.id, data: data, supervisorUid: supervisorUid);
}

// yyyy-MM-dd for every day from..to (work_records.date / daily_sessions.date).
List<String> ymdDays(DateTime from, DateTime to) => [
  for (var d = DateTime(from.year, from.month, from.day); !d.isAfter(to); d = DateTime(d.year, d.month, d.day + 1))
    _ymd(d),
];

List<List<T>> _chunks<T>(List<T> all, int n) =>
    [for (var i = 0; i < all.length; i += n) all.sublist(i, i + n > all.length ? all.length : i + n)];

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

class LoadingBillsScreen extends StatefulWidget {
  // Test seams; production passes none.
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final bool? isWebOverride;
  final ReceiptPrinter? printerOverride;
  final Future<PrinterSettings> Function()? settingsLoader;
  final DateTime? nowOverride;
  final BillPngSaver? pngSaverOverride;
  const LoadingBillsScreen({
    super.key,
    this.firestoreOverride,
    this.currentUidOverride,
    this.isWebOverride,
    this.printerOverride,
    this.settingsLoader,
    this.nowOverride,
    this.pngSaverOverride,
  });

  @override
  State<LoadingBillsScreen> createState() => _LoadingBillsScreenState();
}

// Typing pause before the all-dates server lookup of a bill number.
const kNumberSearchDebounce = Duration(milliseconds: 400);

class _LoadingBillsScreenState extends State<LoadingBillsScreen> {
  Timer? _numberDebounce;
  FirebaseFirestore get _db => widget.firestoreOverride ?? FirebaseFirestore.instance;
  String? get _uid => widget.currentUidOverride ?? FirebaseAuth.instance.currentUser?.uid;
  bool get _isWeb => widget.isWebOverride ?? kIsWeb;

  LoadingBillsViewer _viewer = LoadingBillsViewer.none;
  String? _myRole;
  bool _loading = true;
  String? _error;
  // Loads + bills of the date range (see _fetch).
  List<LoadDoc> _loads = const [];
  List<LoadingBill> _bills = const [];
  // All-dates bill number lookup results.
  List<LoadDoc> _foundLoads = const [];
  List<LoadingBill> _foundBills = const [];
  bool _looking = false;
  int _lookupSeq = 0;
  // The company an unprinted bill would print with (this phone's
  // "Company on bill", default (a)).
  BillCompany _company = BillCompanyChoice.profile(const PrinterSettings(), CompanyOption.a);

  late DateTime _from;
  late DateTime _to;
  String? _supervisor;
  String? _site;
  LoadingBillsStatus _status = LoadingBillsStatus.all;
  final _lorry = TextEditingController();
  final _number = TextEditingController();

  @override
  void initState() {
    super.initState();
    final now = widget.nowOverride ?? DateTime.now();
    _to = DateTime(now.year, now.month, now.day);
    _from = _to.subtract(const Duration(days: 30));
    _start();
  }

  @override
  void dispose() {
    _numberDebounce?.cancel();
    _lorry.dispose();
    _number.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final uid = _uid;
      final me = uid == null ? null : (await _db.collection('users').doc(uid).get()).data();
      _myRole = me?['role'] as String?;
      _viewer = loadingBillsViewerFor(_myRole);
      await _loadDefaultCompany();
      await _fetch();
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Could not load the bills: $e';
        });
      }
    }
  }

  // The central print style (settings/loadingBillPrint; widget.settingsLoader
  // = the phone's saved settings, for the printer only).
  Future<PrinterSettings> _printSettings() async =>
      (await loadBillPrintStyle(_db, deviceLoader: widget.settingsLoader)).settings;

  Future<void> _loadDefaultCompany() async {
    try {
      final s = await _printSettings();
      var c = (await BillCompanyChoice.load()).resolve(s);
      if (c.name.isEmpty) c = BillCompanyChoice.profile(s, CompanyOption.a);
      _company = c;
    } catch (_) {
      // Keep profile (a) of the default settings.
    }
  }

  // Bills by id (documentId whereIn, 30 per query): the bill docs of loads
  // the range query of bills did not return.
  Future<List<LoadingBill>> _billsById(Iterable<String> ids) async {
    final col = _db.collection(kLoadingBillsCollection);
    final snaps = await Future.wait([
      for (final c in _chunks(ids.toSet().toList(), 30)) col.where(FieldPath.documentId, whereIn: c).get(),
    ]);
    return [for (final s in snaps) for (final d in s.docs) LoadingBill.fromMap(d.id, d.data())];
  }

  // Admin / management (the Site Reports / Transport Record query):
  //   1. collectionGroup('work_records') isLoadingCategory == true, date in
  //      range (composite index isLoadingCategory + date, already in
  //      firestore.indexes.json);
  //   2. loading_bills issuedAt in range (single-field index), as before;
  //   3. loading_bills by id for loads whose bill 2. did not return.
  // Supervisor (loads carry no supervisorUid; sessions do):
  //   1. daily_sessions supervisorUid == me AND date in [days], 30 days per
  //      query (equality only: no composite index);
  //   2. each session's work_records isLoadingCategory == true;
  //   3. own loading_bills (supervisorUid == me), as before.
  Future<void> _fetch() async {
    if (_viewer == LoadingBillsViewer.none) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final billsCol = _db.collection(kLoadingBillsCollection);
      final f = _filter;
      final List<LoadDoc> loads;
      final List<LoadingBill> bills;
      if (_viewer == LoadingBillsViewer.supervisor) {
        final sessionsCol = _db.collection('daily_sessions');
        final days = ymdDays(f.from, f.to);
        final sessionSnaps = await Future.wait([
          for (final c in _chunks(days, 30))
            sessionsCol.where('supervisorUid', isEqualTo: _uid).where('date', whereIn: c).get(),
        ]);
        final sessions = [for (final s in sessionSnaps) ...s.docs];
        final results = await Future.wait([
          billsCol.where('supervisorUid', isEqualTo: _uid).get(),
          for (final s in sessions) s.reference.collection('work_records').where('isLoadingCategory', isEqualTo: true).get(),
        ]);
        bills = [for (final d in results.first.docs) LoadingBill.fromMap(d.id, d.data())];
        loads = [
          for (final s in results.skip(1))
            for (final d in s.docs) ?loadDocOf(d, supervisorUid: _uid),
        ];
      } else {
        final results = await Future.wait([
          _db
              .collectionGroup('work_records')
              .where('isLoadingCategory', isEqualTo: true)
              .where('date', isGreaterThanOrEqualTo: _ymd(f.from))
              .where('date', isLessThanOrEqualTo: _ymd(f.to))
              .get(),
          billsCol
              .where('issuedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(f.from))
              .where('issuedAt', isLessThan: Timestamp.fromDate(f.toExclusive))
              .orderBy('issuedAt', descending: true)
              .limit(1000)
              .get(),
        ]);
        loads = [for (final d in results[0].docs) ?loadDocOf(d)];
        final inRange = [for (final d in results[1].docs) LoadingBill.fromMap(d.id, d.data())];
        final have = {for (final b in inRange) b.id};
        final missing = [
          for (final l in loads)
            if (!have.contains(loadingBillDocId(l.sessionId, l.recordId))) loadingBillDocId(l.sessionId, l.recordId),
        ];
        bills = [...inRange, ...await _billsById(missing)];
      }
      if (!mounted) return;
      setState(() {
        _loads = loads;
        _bills = bills;
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Could not load the bills: $e';
        });
      }
    }
  }

  // Typed bill number, all dates. Firestore has no "contains", so the
  // server is asked for the exact spellings (billNumberLookupCandidates:
  // whereIn) and numbers that START with the typed text (>= q, < q+''):
  //   - loads: collectionGroup('work_records') on billNumber (needs the
  //     collection-group single-field index on work_records.billNumber);
  //   - bills: loading_bills on billNumber (admin / management; automatic
  //     single-field index) + the bills of the loads found, by id.
  // Supervisors: only loads whose session is theirs (session doc read);
  // their own bills are all loaded already. Within the loaded date range
  // "contains" is full.
  Future<void> _lookupNumber() async {
    final q = _number.text.trim();
    final seq = ++_lookupSeq;
    if (q.isEmpty || _viewer == LoadingBillsViewer.none) {
      if (_foundLoads.isNotEmpty || _foundBills.isNotEmpty || _looking) {
        setState(() {
          _foundLoads = const [];
          _foundBills = const [];
          _looking = false;
        });
      }
      return;
    }
    setState(() => _looking = true);
    try {
      final supervisor = _viewer == LoadingBillsViewer.supervisor;
      final prefixes = {q, q.toUpperCase()}.toList();
      final candidates = billNumberLookupCandidates(q);
      Iterable<Future<QuerySnapshot<Map<String, dynamic>>>> byNumber(Query<Map<String, dynamic>> base) => [
        base.where('billNumber', whereIn: candidates).limit(50).get(),
        for (final p in prefixes)
          base.where('billNumber', isGreaterThanOrEqualTo: p).where('billNumber', isLessThan: '$p').limit(50).get(),
      ];
      final loadSnaps = await Future.wait(byNumber(_db.collectionGroup('work_records')));
      final billSnaps = supervisor ? const <QuerySnapshot<Map<String, dynamic>>>[] : await Future.wait(byNumber(_db.collection(kLoadingBillsCollection)));
      var loads = <String, LoadDoc>{
        for (final l in [for (final s in loadSnaps) for (final d in s.docs) ?loadDocOf(d)])
          loadingBillDocId(l.sessionId, l.recordId): l,
      };
      if (supervisor) {
        final sessionIds = {for (final l in loads.values) l.sessionId}.toList();
        final sessions = await Future.wait([for (final id in sessionIds) _db.collection('daily_sessions').doc(id).get()]);
        final mine = {for (final s in sessions) if (s.data()?['supervisorUid'] == _uid) s.id};
        loads = {
          for (final e in loads.entries)
            if (mine.contains(e.value.sessionId))
              e.key: (sessionId: e.value.sessionId, recordId: e.value.recordId, data: e.value.data, supervisorUid: _uid),
        };
      }
      final bills = <String, LoadingBill>{
        for (final s in billSnaps)
          for (final d in s.docs) d.id: LoadingBill.fromMap(d.id, d.data()),
      };
      if (!supervisor) {
        final known = {...bills.keys, for (final b in _bills) b.id};
        for (final b in await _billsById(loads.keys.where((id) => !known.contains(id)))) {
          bills[b.id] = b;
        }
      }
      if (!mounted || seq != _lookupSeq) return;
      setState(() {
        _foundLoads = loads.values.toList();
        _foundBills = bills.values.toList();
        _looking = false;
      });
    } catch (e) {
      if (!mounted || seq != _lookupSeq) return;
      setState(() {
        _looking = false;
        _error = 'Could not search all dates: $e';
      });
    }
  }

  List<LoadingBillRow> get _pool {
    final loads = {
      for (final l in [..._loads, ..._foundLoads]) loadingBillDocId(l.sessionId, l.recordId): l,
    };
    final bills = {for (final b in [..._bills, ..._foundBills]) b.id: b};
    return mergeLoadsAndBills(loads.values, bills.values, _company);
  }

  Future<void> _downloadRow(LoadingBillRow r) async {
    final b = r.display;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final name = await downloadBillPng(
        db: _db,
        bill: b,
        settingsLoader: _printSettings,
        saver: widget.pngSaverOverride,
      );
      if (name != null) messenger?.showSnackBar(SnackBar(content: Text('Saved $name')));
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('Could not make the PNG: $e')));
    }
  }

  LoadingBillsFilter get _filter => LoadingBillsFilter(
    from: _from,
    to: _to,
    supervisorName: _supervisor,
    siteName: _site,
    lorry: _lorry.text,
    billNumber: _number.text,
  );

  Future<void> _pickDate(bool from) async {
    final d = await showDatePicker(
      context: context,
      initialDate: from ? _from : _to,
      firstDate: DateTime(2024),
      lastDate: DateTime(2100),
    );
    if (d == null) return;
    setState(() {
      if (from) {
        _from = d;
        if (_to.isBefore(_from)) _to = _from;
      } else {
        _to = d;
        if (_from.isAfter(_to)) _from = _to;
      }
    });
    await _fetch();
  }

  void _open(LoadingBillRow r) => Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => LoadingBillDetailScreen(
        billId: r.id,
        // No bill doc yet: the bill built from the load (nothing written).
        draft: r.bill == null ? r.draftBill : null,
        firestoreOverride: widget.firestoreOverride,
        canReprint: canReprintFromBillsList(_viewer, isWeb: _isWeb),
        printerOverride: widget.printerOverride,
        settingsLoader: widget.settingsLoader,
        currentUidOverride: widget.currentUidOverride,
        canDownload: canDownloadBillPng(_viewer),
        pngSaverOverride: widget.pngSaverOverride,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final pool = _pool;
    final matching = filterLoadingBillRows(pool, _filter);
    final printedCount = matching.where((r) => r.printed).length;
    final counts = {
      LoadingBillsStatus.all: matching.length,
      LoadingBillsStatus.printed: printedCount,
      LoadingBillsStatus.notPrinted: matching.length - printedCount,
    };
    final shown = [for (final r in matching) if (rowMatchesStatus(r, _status)) r];
    final canDownload = canDownloadBillPng(_viewer);
    final supervisors = {for (final r in pool) r.display.supervisorName}.where((n) => n.isNotEmpty).toList()..sort();
    final sites = {for (final r in pool) r.display.loadingSiteName}.where((n) => n.isNotEmpty).toList()..sort();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Loading Bills'),
        actions: [
          IconButton(
            key: const ValueKey('loading-bills-refresh'),
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _fetch,
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: _viewer == LoadingBillsViewer.none && !_loading
              ? const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('You cannot view loading bills.', key: ValueKey('loading-bills-no-access')),
                )
              : ListView(
                  padding: const EdgeInsets.all(12),
                  children: [
                    if (_viewer == LoadingBillsViewer.supervisor)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: Text('Your bills only.', key: ValueKey('loading-bills-own-only')),
                      ),
                    if (_viewer == LoadingBillsViewer.management)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: Text('View only.', key: ValueKey('loading-bills-view-only')),
                      ),
                    TextField(
                      key: const ValueKey('loading-bills-number'),
                      controller: _number,
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search),
                        hintText: 'Search bill number (all dates)',
                        isDense: true,
                        border: const OutlineInputBorder(),
                        suffixIcon: _number.text.isEmpty
                            ? null
                            : IconButton(
                                key: const ValueKey('loading-bills-number-clear'),
                                tooltip: 'Clear',
                                icon: const Icon(Icons.clear),
                                onPressed: () {
                                  _numberDebounce?.cancel();
                                  _number.clear();
                                  setState(() {});
                                  _lookupNumber();
                                },
                              ),
                      ),
                      onChanged: (_) {
                        setState(() {}); // the loaded list filters at once
                        _numberDebounce?.cancel();
                        _numberDebounce = Timer(kNumberSearchDebounce, _lookupNumber);
                      },
                      onSubmitted: (_) {
                        _numberDebounce?.cancel();
                        _lookupNumber();
                      },
                    ),
                    if (_number.text.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          _looking ? 'Searching all dates...' : 'Searching all dates (date range ignored).',
                          key: const ValueKey('loading-bills-all-dates'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('loading-bills-from'),
                          onPressed: () => _pickDate(true),
                          icon: const Icon(Icons.date_range, size: 18),
                          label: Text('From ${_ymd(_from)}'),
                        ),
                        OutlinedButton.icon(
                          key: const ValueKey('loading-bills-to'),
                          onPressed: () => _pickDate(false),
                          icon: const Icon(Icons.date_range, size: 18),
                          label: Text('To ${_ymd(_to)}'),
                        ),
                        if (_viewer != LoadingBillsViewer.supervisor)
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 220),
                            child: DropdownButton<String?>(
                              key: const ValueKey('loading-bills-supervisor'),
                              isExpanded: true,
                              value: supervisors.contains(_supervisor) ? _supervisor : null,
                              hint: const Text('All supervisors'),
                              items: [
                                const DropdownMenuItem<String?>(value: null, child: Text('All supervisors')),
                                for (final n in supervisors)
                                  DropdownMenuItem<String?>(value: n, child: Text(n, overflow: TextOverflow.ellipsis)),
                              ],
                              onChanged: (v) => setState(() => _supervisor = v),
                            ),
                          ),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: DropdownButton<String?>(
                            key: const ValueKey('loading-bills-site'),
                            isExpanded: true,
                            value: sites.contains(_site) ? _site : null,
                            hint: const Text('All sites'),
                            items: [
                              const DropdownMenuItem<String?>(value: null, child: Text('All sites')),
                              for (final n in sites)
                                DropdownMenuItem<String?>(value: n, child: Text(n, overflow: TextOverflow.ellipsis)),
                            ],
                            onChanged: (v) => setState(() => _site = v),
                          ),
                        ),
                        SizedBox(
                          width: 160,
                          child: TextField(
                            key: const ValueKey('loading-bills-lorry'),
                            controller: _lorry,
                            decoration: const InputDecoration(labelText: 'Lorry', isDense: true),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    // Status: counts of the rows matching the other filters.
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final (st, label, key) in const [
                          (LoadingBillsStatus.all, 'All', 'all'),
                          (LoadingBillsStatus.printed, 'Printed', 'printed'),
                          (LoadingBillsStatus.notPrinted, 'Not printed', 'not-printed'),
                        ])
                          ChoiceChip(
                            key: ValueKey('loading-bills-filter-$key'),
                            label: Text('$label ${counts[st]}'),
                            selected: _status == st,
                            onSelected: (_) => setState(() => _status = st),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (_error != null)
                      Text(_error!, key: const ValueKey('loading-bills-error'), style: const TextStyle(color: Colors.red)),
                    if (_loading)
                      const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator())
                    else if (shown.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('No bills for these filters.', key: ValueKey('loading-bills-empty')),
                      )
                    else ...[
                      Text('${shown.length} bill(s)', key: const ValueKey('loading-bills-count')),
                      for (final r in shown)
                        Card(
                          child: ListTile(
                            key: ValueKey('loading-bills-row-${r.id}'),
                            title: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    '${r.hasNumber ? 'Bill No ${r.billNumber}' : 'No number'}  ·  ${r.display.lorryNumber}',
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                BillPrintStatusChip(key: ValueKey('loading-bills-status-${r.id}'), printCount: r.printCount),
                              ],
                            ),
                            subtitle: Text(
                              '${r.at == null ? '-' : formatBillDateTime(r.at!)}  ·  '
                              '${r.display.loadingSiteName} -> ${r.display.unloadingSiteName}\n'
                              '${r.display.supervisorName}  ·  ${r.display.materialType}  ·  ${r.display.companyName}',
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                            isThreeLine: true,
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (canDownload)
                                  IconButton(
                                    key: ValueKey('loading-bills-png-${r.id}'),
                                    tooltip: 'Download PNG',
                                    icon: const Icon(Icons.download),
                                    onPressed: () => _downloadRow(r),
                                  ),
                                const Icon(Icons.chevron_right),
                              ],
                            ),
                            onTap: () => _open(r),
                          ),
                        ),
                    ],
                  ],
                ),
        ),
      ),
    );
  }
}

// One bill: the copy as printed (any print), its print history and the
// company change, if any.
class LoadingBillDetailScreen extends StatefulWidget {
  final String billId;
  final bool canReprint;
  final FirebaseFirestore? firestoreOverride;
  final ReceiptPrinter? printerOverride;
  final Future<PrinterSettings> Function()? settingsLoader;
  final String? currentUidOverride;
  final bool canDownload;
  final BillPngSaver? pngSaverOverride;
  // A load that was never printed (no bill doc): shown as the draft built
  // from the load. Once printed, the bill doc takes over (stream).
  final LoadingBill? draft;
  const LoadingBillDetailScreen({
    super.key,
    required this.billId,
    this.draft,
    required this.canReprint,
    this.firestoreOverride,
    this.printerOverride,
    this.settingsLoader,
    this.currentUidOverride,
    this.canDownload = true,
    this.pngSaverOverride,
  });

  @override
  State<LoadingBillDetailScreen> createState() => _LoadingBillDetailScreenState();
}

class _LoadingBillDetailScreenState extends State<LoadingBillDetailScreen> {
  FirebaseFirestore get _db => widget.firestoreOverride ?? FirebaseFirestore.instance;
  DocumentReference<Map<String, dynamic>> get _ref => _db.collection(kLoadingBillsCollection).doc(widget.billId);
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _billStream = _ref.snapshots();
  late final Stream<QuerySnapshot<Map<String, dynamic>>> _printsStream =
      _ref.collection(kBillPrintsCollection).orderBy('printNumber', descending: true).snapshots();
  String? _selectedPrintId;
  // Lines rebuilt from the bill (no saved copy): printer settings, read once.
  late final Future<PrinterSettings> _settings =
      loadBillPrintStyle(_db, deviceLoader: widget.settingsLoader).then((s) => s.settings);

  Future<void> _download(LoadingBill b, Map<String, dynamic>? copy) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final name = await downloadBillPng(
        db: _db,
        bill: b,
        copy: copy,
        settingsLoader: () => _settings,
        saver: widget.pngSaverOverride,
      );
      if (name != null) messenger?.showSnackBar(SnackBar(content: Text('Saved $name')));
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('Could not make the PNG: $e')));
    }
  }

  // No saved copy: the bill rebuilt from its own data with the printer's
  // lines (printed -> as its latest print, with the watermark).
  Widget _rebuilt(LoadingBill b) => FutureBuilder<PrinterSettings>(
    future: _settings,
    builder: (context, snap) {
      final s = snap.data;
      if (s == null) {
        return snap.hasError ? Text('Could not read the printer settings: ${snap.error}') : const LinearProgressIndicator();
      }
      final src = billPngSource(b, settings: s);
      return BillPreview(
        key: const ValueKey('bill-detail-rebuilt'),
        lines: src.lines,
        printedWatermark: src.watermark,
      );
    },
  );

  Future<void> _reprint(LoadingBill b) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final rec = await _db
          .collection('daily_sessions').doc(b.sessionId)
          .collection('work_records').doc(b.recordId)
          .get();
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => LoadingBillScreen(
            sessionId: b.sessionId,
            recordId: b.recordId,
            record: rec.data() ?? const {},
            loadingSiteId: b.loadingSiteId,
            loadingSiteName: b.loadingSiteName,
            supervisorName: b.supervisorName,
            firestoreOverride: widget.firestoreOverride,
            currentUidOverride: widget.currentUidOverride,
            printerOverride: widget.printerOverride,
            settingsLoader: widget.settingsLoader,
          ),
        ),
      );
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('Could not open the bill: $e')));
    }
  }

  String _when(Object? t) => t is Timestamp ? formatBillDateTime(t.toDate()) : '(saving...)';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Loading Bill')),
      body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: _billStream,
        builder: (context, billSnap) {
          final saved = billSnap.data?.data();
          final draft = saved == null ? widget.draft : null;
          final data = saved ?? (draft != null ? const <String, dynamic>{} : null);
          if (data == null) {
            return Center(
              child: billSnap.connectionState == ConnectionState.waiting
                  ? const CircularProgressIndicator()
                  : const Text('Bill not found.'),
            );
          }
          final b = draft ?? LoadingBill.fromMap(widget.billId, data);
          return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: _printsStream,
            builder: (context, printsSnap) {
              final prints = printsSnap.data?.docs ?? const [];
              final selected = prints.where((p) => p.id == _selectedPrintId).firstOrNull ?? prints.firstOrNull;
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      Text(b.billNumber.isEmpty ? 'No number' : 'Bill No ${b.billNumber}',
                          style: Theme.of(context).textTheme.titleLarge),
                      const SizedBox(height: 4),
                      Text(
                        '${b.issuedAt == null ? '-' : formatBillDateTime(b.issuedAt!)}  ·  Lorry ${b.lorryNumber}\n'
                        '${b.loadingSiteName} -> ${b.unloadingSiteName}\n'
                        'Supervisor: ${b.supervisorName}  ·  Type: ${b.materialType}\n'
                        'Company: ${b.companyName}${(b.companyPhone ?? '').isEmpty ? '' : '  TEL: ${b.companyPhone}'}'
                        '${draft != null ? ' (would print; not saved yet)' : ''}\n'
                        'Printed ${b.printCount} time(s)',
                        key: const ValueKey('bill-detail-summary'),
                      ),
                      if (data['companyChangedAt'] != null || data['previousCompanyName'] != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          'Company changed from ${data['previousCompanyName'] ?? '-'} to ${b.companyName} '
                          'by ${data['companyChangedByName'] ?? '-'} on ${_when(data['companyChangedAt'])}',
                          key: const ValueKey('bill-detail-company-change'),
                          style: const TextStyle(color: Colors.deepOrange),
                        ),
                      ],
                      if (widget.canReprint) ...[
                        const SizedBox(height: 12),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: ElevatedButton.icon(
                            key: const ValueKey('bill-detail-reprint'),
                            onPressed: () => _reprint(b),
                            icon: const Icon(Icons.print),
                            label: Text(b.printCount >= 1 ? 'Reprint' : 'Print'),
                          ),
                        ),
                      ],
                      const Divider(height: 28),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            b.printCount >= 1 ? 'Copy as printed' : 'Bill (not printed yet)',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          BillPrintStatusChip(key: const ValueKey('bill-detail-status'), printCount: b.printCount),
                          if (widget.canDownload)
                            OutlinedButton.icon(
                              key: const ValueKey('bill-detail-png'),
                              onPressed: () => _download(b, b.printCount >= 1 ? selected?.data() : null),
                              icon: const Icon(Icons.download, size: 18),
                              label: Text(selected != null && b.printCount >= 1
                                  ? 'Download PNG (print #${selected.data()['printNumber']})'
                                  : 'Download PNG'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (selected == null || b.printCount < 1) ...[
                        Text(
                          b.printCount >= 1
                              ? 'No saved copy (printed before copies were kept). Shown rebuilt from the bill data.'
                              : 'Not printed yet: draft built from the bill data.',
                          key: const ValueKey('bill-detail-no-copy'),
                        ),
                        const SizedBox(height: 8),
                        _rebuilt(b),
                      ] else ...[
                        Text(
                          'Print #${selected.data()['printNumber']}  ·  ${_when(selected.data()['printedAt'])}  ·  '
                          '${selected.data()['printedByName'] ?? ''}',
                          key: const ValueKey('bill-detail-copy-label'),
                        ),
                        const SizedBox(height: 8),
                        BillPreview(
                          key: ValueKey('bill-detail-copy-${selected.id}'),
                          lines: billLinesFromMaps(selected.data()['lines']),
                          printedWatermark: true,
                        ),
                      ],
                      const Divider(height: 28),
                      Text('Print history', style: Theme.of(context).textTheme.titleMedium),
                      for (final p in prints)
                        ListTile(
                          key: ValueKey('bill-detail-print-${p.data()['printNumber']}'),
                          contentPadding: EdgeInsets.zero,
                          selected: p.id == selected?.id,
                          leading: CircleAvatar(child: Text('${p.data()['printNumber']}')),
                          title: Text(
                            '${_when(p.data()['printedAt'])}  ·  ${p.data()['printedByName'] ?? ''}',
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${p.data()['companyName'] ?? ''}  ·  ${p.data()['via'] ?? ''}',
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () => setState(() => _selectedPrintId = p.id),
                        ),
                      if (prints.isEmpty) const Text('No prints saved yet.'),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
