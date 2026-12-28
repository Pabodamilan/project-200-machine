// Central print style of the Loading Bill: ONE Firestore doc,
// settings/loadingBillPrint, written by admin / owner / management in
// "Bill print style" (bill_print_style_screen.dart), read by every phone
// that prints or previews a bill.
//
// Fields (same names as the local PrinterSettings):
//   charsPerLine (int 24..32), letterSpacing (int 0..2),
//   companyStyle ('bold' | 'doubleWidth' | 'doubleHeight'),
//   companyLetterSpacing (int 1..4), boldHeadings (bool),
//   bodyFont ('a' | 'b'), doubleStrike (bool), boldBody (bool),
//   frame ('none' | 'simpleAscii' | 'doubleAscii' | 'boxGbk'),
//   companyAName, companyAPhone, companyBName, companyBPhone (strings),
//   settingsVersion (int, +1 on every save), updatedAt (server time),
//   updatedByUid, updatedByName.
// Missing doc or field = today's default. Nothing is written automatically.
//
// Device-specific (stays in SharedPreferences): the chosen Bluetooth
// printer (address + name) and the "Company on bill" choice. The old
// per-phone style values are left in SharedPreferences but ignored.
//
// Offline: every successful read is cached on the phone
// (SharedPreferences 'loading_bill.printStyleCache'); when the read fails
// the cached copy is used (none -> defaults).
import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'receipt_printer.dart';

const String kSettingsCollection = 'settings';
const String kBillPrintStyleDocId = 'loadingBillPrint';
const String kPrintStyleCacheKey = 'loading_bill.printStyleCache';

// Who edits the central style.
bool canEditBillPrintStyle(String? role) => role == 'admin' || role == 'owner' || role == 'management';

// The style fields of `s` (no printer, no metadata).
Map<String, dynamic> printStyleFields(PrinterSettings s) => {
  'charsPerLine': s.charsPerLine,
  'letterSpacing': s.letterSpacing,
  'companyStyle': s.companyStyle.name,
  'companyLetterSpacing': s.companyLetterSpacing,
  'boldHeadings': s.boldHeadings,
  'bodyFont': s.bodyFont.name,
  'doubleStrike': s.doubleStrike,
  'boldBody': s.boldBody,
  'frame': s.frame.name,
  'companyAName': s.companyAName,
  'companyAPhone': s.companyAPhone,
  'companyBName': s.companyBName,
  'companyBPhone': s.companyBPhone,
};

// Central fields -> PrinterSettings; anything missing or of the wrong type
// is the default. The printer (address / name) comes from the phone.
PrinterSettings printStyleFromFields(Map<String, dynamic>? data, {String? printerAddress, String? printerName}) {
  final d = data ?? const <String, dynamic>{};
  int? i(String k) => d[k] is num ? (d[k] as num).toInt() : null;
  bool? b(String k) => d[k] is bool ? d[k] as bool : null;
  String? s(String k) => d[k] is String ? d[k] as String : null;
  T e<T extends Enum>(List<T> values, String k, T fallback) =>
      values.firstWhere((v) => v.name == d[k], orElse: () => fallback);
  return PrinterSettings(
    printerAddress: printerAddress,
    printerName: printerName,
    charsPerLine: i('charsPerLine') ?? kDefaultCharsPerLine,
    letterSpacing: i('letterSpacing') ?? kDefaultLetterSpacing,
    companyStyle: e(CompanyNameStyle.values, 'companyStyle', CompanyNameStyle.bold),
    companyLetterSpacing: i('companyLetterSpacing') ?? kDefaultCompanyLetterSpacing,
    boldHeadings: b('boldHeadings') ?? false,
    bodyFont: e(BodyFont.values, 'bodyFont', BodyFont.a),
    doubleStrike: b('doubleStrike') ?? false,
    boldBody: b('boldBody') ?? false,
    frame: e(FrameStyle.values, 'frame', FrameStyle.none),
    companyAName: s('companyAName') ?? kDefaultCompanyAName,
    companyAPhone: s('companyAPhone') ?? kDefaultCompanyPhone,
    companyBName: s('companyBName') ?? kDefaultCompanyBName,
    companyBPhone: s('companyBPhone') ?? kDefaultCompanyPhone,
  );
}

// Defaults with this phone's printer.
PrinterSettings defaultPrintStyle(PrinterSettings? device) =>
    printStyleFromFields(null, printerAddress: device?.printerAddress, printerName: device?.printerName);

// Same style (printer aside)?
bool samePrintStyle(PrinterSettings a, PrinterSettings b) {
  final x = printStyleFields(a), y = printStyleFields(b);
  return x.keys.every((k) => x[k] == y[k]);
}

class BillPrintStyle {
  // The central style with this phone's printer.
  final PrinterSettings settings;
  // settings/loadingBillPrint.settingsVersion; 0 = never saved (defaults).
  final int version;
  final bool exists;
  // The read failed: the phone's last known copy (or the defaults).
  final bool fromCache;
  final DateTime? updatedAt;
  final String updatedByName;
  const BillPrintStyle(
    this.settings, {
    required this.version,
    required this.exists,
    this.fromCache = false,
    this.updatedAt,
    this.updatedByName = '',
  });
}

class BillPrintStyleService {
  final FirebaseFirestore db;
  BillPrintStyleService(this.db);

  DocumentReference<Map<String, dynamic>> get ref => db.collection(kSettingsCollection).doc(kBillPrintStyleDocId);

  // Fresh from the server (cached for offline use); the read fails -> the
  // cached copy; no cache -> defaults. Never throws.
  Future<BillPrintStyle> load({PrinterSettings? device, Duration timeout = const Duration(seconds: 8)}) async {
    final addr = device?.printerAddress, name = device?.printerName;
    try {
      final snap = await ref.get().timeout(timeout);
      final d = snap.data();
      final version = d?['settingsVersion'] is num ? (d!['settingsVersion'] as num).toInt() : 0;
      await _writeCache(d == null ? null : {...printStyleFields(printStyleFromFields(d)), 'settingsVersion': version});
      return BillPrintStyle(
        printStyleFromFields(d, printerAddress: addr, printerName: name),
        version: version,
        exists: d != null,
        updatedAt: (d?['updatedAt'] as Timestamp?)?.toDate(),
        updatedByName: (d?['updatedByName'] ?? '').toString(),
      );
    } catch (_) {
      final c = await _readCache();
      return BillPrintStyle(
        printStyleFromFields(c, printerAddress: addr, printerName: name),
        version: c?['settingsVersion'] is num ? (c!['settingsVersion'] as num).toInt() : 0,
        exists: c != null,
        fromCache: true,
      );
    }
  }

  // Writes the whole style (all fields), settingsVersion + 1, in one
  // transaction. Returns the new version.
  Future<int> save(PrinterSettings s, {required String uid, required String name}) =>
      db.runTransaction<int>((tx) async {
        final cur = await tx.get(ref);
        final old = cur.data()?['settingsVersion'];
        final next = (old is num ? old.toInt() : 0) + 1;
        tx.set(ref, {
          ...printStyleFields(s),
          'settingsVersion': next,
          'updatedAt': FieldValue.serverTimestamp(),
          'updatedByUid': uid,
          'updatedByName': name,
        });
        return next;
      });

  Future<void> _writeCache(Map<String, dynamic>? data) async {
    try {
      final p = await SharedPreferences.getInstance();
      if (data == null) {
        await p.remove(kPrintStyleCacheKey);
      } else {
        await p.setString(kPrintStyleCacheKey, jsonEncode(data));
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> _readCache() async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(kPrintStyleCacheKey);
      return raw == null ? null : (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }
}

// The settings a bill prints / previews with: the central style + this
// phone's printer (deviceLoader = the phone's saved settings; only the
// printer address / name are used).
Future<BillPrintStyle> loadBillPrintStyle(FirebaseFirestore db, {Future<PrinterSettings> Function()? deviceLoader}) async {
  PrinterSettings? device;
  try {
    device = await (deviceLoader ?? PrinterSettings.load)();
  } catch (_) {}
  return BillPrintStyleService(db).load(device: device);
}
