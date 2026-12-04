// SERVICE DETAILS — every field of every service_records doc as one table
// (All trucks / Truck by truck summary / Per truck), a full detail sheet,
// and PDF / PNG / Excel / CSV exports.
//
// Reads only: service_records (date-ranged, cursor-paged, "Load more"),
// trucks (one read: Company / Private), service_items (one read: interval
// km/days for "next due"). The per-record events subcollection (approval
// history) is read only by the detail sheet and the per-truck export.
// Gate: SERVICE_VIEW (admin / owner always) — no new role defaults.
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import 'app_theme.dart';
import 'fuel_logic.dart'
    show colomboMonthRange, colomboDaysRange, colomboDayStart, colomboYmd, colomboYmdHm, kColomboOffset;
import 'fuel_screens.dart' show fuelDur, kFuelCurve;
import 'main.dart'
    show
        ServiceRecordDetails,
        ServiceRecordStatus,
        ServiceRecordDetailsSections,
        ServiceApprovalDetailScreen,
        TruckRepairScaffold,
        TruckOwnership,
        TruckOwnershipFilter,
        UserDirectory,
        hasRepairPerm,
        kPermServiceView,
        truckOwnership,
        truckOwnershipLabel,
        truckOwnershipFilterLabel,
        truckMatchesOwnershipFilter,
        currentUserExportLabel,
        colomboWallClock,
        kDailyCheckTimezone,
        pushWebAware,
        vehicleMatchKey,
        mapWithConcurrencyLimit,
        formatServiceMoneyCents,
        serviceAttachmentsViewer;
import 'widgets/data_table_view.dart';
import 'widgets/table_export.dart';

// ---------------- date range (Asia/Colombo days) ----------------

enum ServiceRangePreset { thisMonth, lastMonth, last3Months, thisYear, allTime, custom }

const Map<ServiceRangePreset, String> kServiceRangeLabels = {
  ServiceRangePreset.thisMonth: 'This month',
  ServiceRangePreset.lastMonth: 'Last month',
  ServiceRangePreset.last3Months: 'Last 3 months',
  ServiceRangePreset.thisYear: 'This year',
  ServiceRangePreset.allTime: 'All time',
  ServiceRangePreset.custom: 'Custom',
};

class ServiceDateRange {
  final ServiceRangePreset preset;
  // [start, end) instants; both null = all time.
  final DateTime? start;
  final DateTime? end;
  const ServiceDateRange(this.preset, this.start, this.end);

  // "This month (2026-12-01 to 2026-12-31)"
  String get label {
    final name = kServiceRangeLabels[preset]!;
    if (start == null || end == null) return name;
    final last = colomboYmd(end!.subtract(const Duration(milliseconds: 1)));
    return '$name (${colomboYmd(start!)} to $last)';
  }

  // Filter chip text: the preset name; a custom range shows its days.
  String get shortLabel {
    if (preset != ServiceRangePreset.custom || start == null || end == null) return kServiceRangeLabels[preset]!;
    return '${colomboYmd(start!)} – ${colomboYmd(end!.subtract(const Duration(milliseconds: 1)))}';
  }
}

ServiceDateRange serviceDateRange(ServiceRangePreset p, DateTime now, {DateTime? from, DateTime? to}) {
  switch (p) {
    case ServiceRangePreset.thisMonth:
      final r = colomboMonthRange(now);
      return ServiceDateRange(p, r.start, r.end);
    case ServiceRangePreset.lastMonth:
      final r = colomboMonthRange(now, offset: -1);
      return ServiceDateRange(p, r.start, r.end);
    case ServiceRangePreset.last3Months:
      return ServiceDateRange(p, colomboMonthRange(now, offset: -2).start, colomboMonthRange(now).end);
    case ServiceRangePreset.thisYear:
      final y = now.toUtc().add(kColomboOffset).year;
      return ServiceDateRange(p, colomboDayStart(y, 1, 1), colomboDayStart(y + 1, 1, 1));
    case ServiceRangePreset.allTime:
      return ServiceDateRange(p, null, null);
    case ServiceRangePreset.custom:
      if (from == null || to == null) return serviceDateRange(ServiceRangePreset.thisMonth, now);
      final r = colomboDaysRange(from, to);
      return ServiceDateRange(p, r.start, r.end);
  }
}

// ---------------- one row = one service record ----------------

class ServiceScheduleInfo {
  final String name;
  final double intervalKm;
  final int? intervalDays;
  const ServiceScheduleInfo({required this.name, required this.intervalKm, this.intervalDays});
}

const String kServiceFilterAll = 'ALL';

String serviceStatusLabel(String status) {
  switch (status) {
    case ServiceRecordStatus.approved:
      return 'APPROVED';
    case ServiceRecordStatus.returned:
      return 'RETURNED';
    default:
      return 'SUBMITTED';
  }
}

Color serviceStatusColor(String status) {
  switch (status) {
    case ServiceRecordStatus.approved:
      return AppColors.success;
    case ServiceRecordStatus.returned:
      return AppColors.danger;
    default:
      return AppColors.warning;
  }
}

class ServiceDetailRow {
  final String id;
  final Map<String, dynamic> data;
  final ServiceRecordDetails d;
  final TruckOwnership ownership;
  final double? nextDueKm;
  final DateTime? nextDueDate;
  const ServiceDetailRow._(this.id, this.data, this.d, this.ownership, this.nextDueKm, this.nextDueDate);

  String get recordNo => d.recordNo;
  String get truck => d.vehicleNumber;
  String get status => d.status;
  String get serviceType => d.scheduleLabel;
  String get scheduleId => (data['scheduleId'] ?? '').toString();
  DateTime? get date => d.serviceDate;
  double? get km => d.km;
  int get itemsCount => d.itemsDone.length + d.itemsNotDone.length;
  int get totalCents => d.totalCents;
  String get garage => d.garageName;
  String get approvalNote => d.returnReason;
  bool get isApproved => status == ServiceRecordStatus.approved;

  // "5 (1 not done)"
  String get itemsText =>
      '$itemsCount${d.itemsNotDone.isEmpty ? '' : ' (${d.itemsNotDone.length} not done)'}';
  String get optionalText => d.optionalItems.isEmpty
      ? '-'
      : '${d.optionalItems.length}: ${d.optionalItems.map((i) => i.name).join(', ')}';
  String get attachmentsText {
    if (d.photos.isEmpty && d.voices.isEmpty) return '-';
    return [
      if (d.photos.isNotEmpty) '${d.photos.length} photo${d.photos.length == 1 ? '' : 's'}',
      if (d.voices.isNotEmpty) '${d.voices.length} voice',
    ].join(' · ');
  }

  // Item names for search.
  Iterable<String> get itemNames => [
        for (final i in d.itemsDone) i.name,
        for (final i in d.itemsNotDone) i.name,
        for (final i in d.optionalItems) i.name,
      ];
}

ServiceDetailRow buildServiceDetailRow(
  String id,
  Map<String, dynamic> data, {
  Map<String, TruckOwnership> ownershipByKey = const {},
  Map<String, ServiceScheduleInfo> schedules = const {},
}) {
  final d = ServiceRecordDetails.fromData(data);
  final sched = schedules[(data['scheduleId'] ?? '').toString()];
  double? nextKm;
  final base = d.milestoneKm ?? d.km;
  if (sched != null && sched.intervalKm > 0 && base != null) nextKm = base + sched.intervalKm;
  DateTime? nextDate;
  final days = (data['dueIntervalDays'] as num?)?.toInt() ?? sched?.intervalDays;
  if (days != null && days > 0 && d.serviceDate != null) nextDate = d.serviceDate!.add(Duration(days: days));
  return ServiceDetailRow._(
    id,
    data,
    d,
    ownershipByKey[vehicleMatchKey(d.vehicleNumber)] ?? TruckOwnership.notSet,
    nextKm,
    nextDate,
  );
}

// ---------------- filters ----------------

class ServiceDetailFilters {
  // Empty = all trucks. Matched by vehicleMatchKey ("LM-6435" == "LM 6435").
  final Set<String> trucks;
  final String status;
  final TruckOwnershipFilter ownership;
  final String serviceType;
  final String search;
  const ServiceDetailFilters({
    this.trucks = const {},
    this.status = kServiceFilterAll,
    this.ownership = TruckOwnershipFilter.all,
    this.serviceType = kServiceFilterAll,
    this.search = '',
  });

  ServiceDetailFilters copyWith({
    Set<String>? trucks,
    String? status,
    TruckOwnershipFilter? ownership,
    String? serviceType,
    String? search,
  }) =>
      ServiceDetailFilters(
        trucks: trucks ?? this.trucks,
        status: status ?? this.status,
        ownership: ownership ?? this.ownership,
        serviceType: serviceType ?? this.serviceType,
        search: search ?? this.search,
      );

  // Count of narrowing filters (the phone "Filters (n)" badge).
  int get activeCount => [
        trucks.isNotEmpty,
        status != kServiceFilterAll,
        ownership != TruckOwnershipFilter.all,
        serviceType != kServiceFilterAll,
      ].where((b) => b).length;
}

List<ServiceDetailRow> filterServiceDetailRows(List<ServiceDetailRow> rows, ServiceDetailFilters f) {
  final truckKeys = {for (final t in f.trucks) vehicleMatchKey(t)};
  final q = f.search.trim().toUpperCase();
  return rows.where((r) {
    if (truckKeys.isNotEmpty && !truckKeys.contains(vehicleMatchKey(r.truck))) return false;
    if (f.status != kServiceFilterAll && r.status != f.status) return false;
    if (!truckMatchesOwnershipFilter(r.ownership, f.ownership)) return false;
    if (f.serviceType != kServiceFilterAll && r.serviceType != f.serviceType) return false;
    if (q.isNotEmpty) {
      final hay = [
        r.recordNo,
        r.truck,
        r.serviceType,
        r.garage,
        r.d.note,
        r.d.doneByName,
        r.d.decidedByName,
        r.approvalNote,
        ...r.itemNames,
      ].join(' | ').toUpperCase();
      if (!hay.contains(q) && !vehicleMatchKey(r.truck).contains(vehicleMatchKey(q))) return false;
    }
    return true;
  }).toList();
}

({int count, int totalCents}) serviceDetailTotals(Iterable<ServiceDetailRow> rows) =>
    (count: rows.length, totalCents: rows.fold(0, (s, r) => s + r.totalCents));

String serviceTotalsText(Iterable<ServiceDetailRow> rows) {
  final t = serviceDetailTotals(rows);
  return '${t.count} service${t.count == 1 ? '' : 's'} · Total ${formatServiceMoneyCents(t.totalCents)}';
}

int _ms(DateTime? d) => d?.millisecondsSinceEpoch ?? 0;

int compareServiceRowsNewestFirst(ServiceDetailRow a, ServiceDetailRow b) {
  final c = _ms(b.date).compareTo(_ms(a.date));
  return c != 0 ? c : b.recordNo.compareTo(a.recordNo);
}

// ---------------- truck by truck summary ----------------

class ServiceTruckSummary {
  final String truck;
  final TruckOwnership ownership;
  final List<ServiceDetailRow> rows; // newest first
  final double? nextDueKm;
  final DateTime? nextDueDate;
  const ServiceTruckSummary(this.truck, this.ownership, this.rows, this.nextDueKm, this.nextDueDate);

  int get count => rows.length;
  int get totalCents => rows.fold(0, (s, r) => s + r.totalCents);
  ServiceDetailRow? get last => rows.isEmpty ? null : rows.first;
  int get pendingCount => rows.where((r) => r.status == ServiceRecordStatus.submitted).length;
}

// Next due for a truck: per schedule, its LATEST approved record's next
// due; the earliest of those (km and date separately).
({double? km, DateTime? date}) serviceNextDue(List<ServiceDetailRow> rows) {
  final latest = <String, ServiceDetailRow>{};
  for (final r in rows.where((r) => r.isApproved)) {
    final key = r.scheduleId.isEmpty ? r.serviceType : r.scheduleId;
    final cur = latest[key];
    if (cur == null || _ms(r.date) > _ms(cur.date)) latest[key] = r;
  }
  double? km;
  DateTime? date;
  for (final r in latest.values) {
    if (r.nextDueKm != null && (km == null || r.nextDueKm! < km)) km = r.nextDueKm;
    if (r.nextDueDate != null && (date == null || r.nextDueDate!.isBefore(date))) date = r.nextDueDate;
  }
  return (km: km, date: date);
}

List<ServiceTruckSummary> buildServiceTruckSummaries(List<ServiceDetailRow> rows) {
  final byKey = <String, List<ServiceDetailRow>>{};
  for (final r in rows) {
    byKey.putIfAbsent(vehicleMatchKey(r.truck), () => []).add(r);
  }
  final out = <ServiceTruckSummary>[];
  for (final list in byKey.values) {
    list.sort(compareServiceRowsNewestFirst);
    final due = serviceNextDue(list);
    out.add(ServiceTruckSummary(list.first.truck, list.first.ownership, list, due.km, due.date));
  }
  out.sort((a, b) => a.truck.compareTo(b.truck));
  return out;
}

// ---------------- columns ----------------

typedef ServiceNameOf = String Function(String? uid, String? storedName);

String _dash(String s) => s.trim().isEmpty ? '-' : s.trim();
String _kmText(double? km) => km == null ? '-' : km.toStringAsFixed(0);
String _dateTimeText(DateTime? d) => d == null ? '-' : colomboYmdHm(d);

// Shown as the Asia/Colombo day (the same days the date-range filter uses).
String _dayText(DateTime? d) => d == null ? '-' : formatTableDate(colomboWallClock(d));

String serviceSubmittedBy(ServiceDetailRow r, ServiceNameOf nameOf) => nameOf(
    r.d.doneByUid.isEmpty ? null : r.d.doneByUid, r.d.doneByName.isEmpty ? null : r.d.doneByName);

String serviceDecidedBy(ServiceDetailRow r, ServiceNameOf nameOf) =>
    r.d.decidedByUid.isEmpty && r.d.decidedByName.isEmpty
        ? '-'
        : nameOf(r.d.decidedByUid.isEmpty ? null : r.d.decidedByUid,
            r.d.decidedByName.isEmpty ? null : r.d.decidedByName);

const String kServiceTestsNone = 'None recorded';

// Every column, key columns first. includeTruck = false drops Truck and
// Company/Private (the per-truck table / per-truck export sections).
List<DataTableColumn<ServiceDetailRow>> serviceDetailColumns({
  required ServiceNameOf nameOf,
  bool includeTruck = true,
}) {
  Widget txt(String s, {bool bold = false}) => Text(
        s.isEmpty ? '-' : s,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: bold ? const TextStyle(fontWeight: FontWeight.w700) : null,
      );
  DataTableColumn<ServiceDetailRow> textCol(String label, double width, String Function(ServiceDetailRow) v,
          {bool bold = false, bool numeric = false, int Function(ServiceDetailRow, ServiceDetailRow)? compare}) =>
      DataTableColumn(
        label: label,
        width: width,
        numeric: numeric,
        cellBuilder: (_, r) => txt(v(r), bold: bold),
        compare: compare ?? (a, b) => v(a).compareTo(v(b)),
        exportValue: v,
      );
  int numCmp(num? a, num? b) => (a ?? -1).compareTo(b ?? -1);

  return [
    DataTableColumn(
      label: 'Date',
      width: 105,
      isDate: true,
      cellBuilder: (_, r) => Text(_dayText(r.date)),
      compare: (a, b) => _ms(a.date).compareTo(_ms(b.date)),
      exportValue: (r) => _dayText(r.date),
    ),
    if (includeTruck) textCol('Truck', 110, (r) => _dash(r.truck), bold: true),
    textCol('Record', 105, (r) => _dash(r.recordNo)),
    if (includeTruck) textCol('Company / Private', 120, (r) => truckOwnershipLabel(r.ownership)),
    textCol('Service type', 150, (r) => r.serviceType),
    DataTableColumn(
      label: 'Status',
      width: 120,
      cellBuilder: (_, r) =>
          DataTableStatusChip(label: serviceStatusLabel(r.status), color: serviceStatusColor(r.status)),
      compare: (a, b) => a.status.compareTo(b.status),
      exportValue: (r) => serviceStatusLabel(r.status),
    ),
    textCol('Km at service', 110, (r) => _kmText(r.km), numeric: true, compare: (a, b) => numCmp(a.km, b.km)),
    textCol('Milestone km', 110, (r) => _kmText(r.d.milestoneKm),
        numeric: true, compare: (a, b) => numCmp(a.d.milestoneKm, b.d.milestoneKm)),
    textCol('Late by km', 95, (r) => r.d.lateKm == null ? '-' : '${r.d.lateKm}',
        numeric: true, compare: (a, b) => numCmp(a.d.lateKm, b.d.lateKm)),
    textCol('Next due km', 110, (r) => _kmText(r.nextDueKm),
        numeric: true, compare: (a, b) => numCmp(a.nextDueKm, b.nextDueKm)),
    textCol('Next due date', 110, (r) => _dayText(r.nextDueDate),
        compare: (a, b) => _ms(a.nextDueDate).compareTo(_ms(b.nextDueDate))),
    textCol('Garage / technician', 160, (r) => _dash(r.garage)),
    textCol('Garage contact', 120, (r) => _dash(r.d.garageContact)),
    textCol('Items', 110, (r) => r.itemsText, compare: (a, b) => a.itemsCount.compareTo(b.itemsCount)),
    textCol('Optional items', 180, (r) => r.optionalText,
        compare: (a, b) => a.d.optionalItems.length.compareTo(b.d.optionalItems.length)),
    textCol('Optional cost', 120, (r) => formatServiceMoneyCents(r.d.optionalTotalCents),
        numeric: true, compare: (a, b) => a.d.optionalTotalCents.compareTo(b.d.optionalTotalCents)),
    textCol('Tests', 110, (_) => kServiceTestsNone),
    textCol('Total cost', 125, (r) => formatServiceMoneyCents(r.totalCents),
        numeric: true, compare: (a, b) => a.totalCents.compareTo(b.totalCents)),
    textCol('Notes', 200, (r) => _dash(r.d.note)),
    textCol('Submitted by', 140, (r) => serviceSubmittedBy(r, nameOf)),
    textCol('Submitted at', 130, (r) => _dateTimeText(r.d.submittedAt),
        compare: (a, b) => _ms(a.d.submittedAt).compareTo(_ms(b.d.submittedAt))),
    textCol('Approved / decided by', 160, (r) => serviceDecidedBy(r, nameOf)),
    textCol('Decided at', 130, (r) => _dateTimeText(r.d.decidedAt),
        compare: (a, b) => _ms(a.d.decidedAt).compareTo(_ms(b.d.decidedAt))),
    textCol('Approval / return note', 180, (r) => _dash(r.approvalNote)),
    textCol('Photos / voice', 120, (r) => r.attachmentsText,
        compare: (a, b) => (a.d.photos.length + a.d.voices.length).compareTo(b.d.photos.length + b.d.voices.length)),
  ];
}

List<DataTableColumn<ServiceTruckSummary>> serviceTruckSummaryColumns() {
  DataTableColumn<ServiceTruckSummary> col(String label, double width, String Function(ServiceTruckSummary) v,
          {bool bold = false, bool numeric = false, int Function(ServiceTruckSummary, ServiceTruckSummary)? compare}) =>
      DataTableColumn(
        label: label,
        width: width,
        numeric: numeric,
        cellBuilder: (_, s) => Text(v(s),
            maxLines: 2, overflow: TextOverflow.ellipsis, style: bold ? const TextStyle(fontWeight: FontWeight.w700) : null),
        compare: compare ?? (a, b) => v(a).compareTo(v(b)),
        exportValue: v,
      );
  return [
    col('Truck', 110, (s) => s.truck, bold: true),
    col('Company / Private', 120, (s) => truckOwnershipLabel(s.ownership)),
    col('Services', 90, (s) => '${s.count}', numeric: true, compare: (a, b) => a.count.compareTo(b.count)),
    col('Total cost', 130, (s) => formatServiceMoneyCents(s.totalCents),
        numeric: true, compare: (a, b) => a.totalCents.compareTo(b.totalCents)),
    DataTableColumn(
      label: 'Last service',
      width: 110,
      isDate: true,
      cellBuilder: (_, s) => Text(_dayText(s.last?.date)),
      compare: (a, b) => _ms(a.last?.date).compareTo(_ms(b.last?.date)),
      exportValue: (s) => _dayText(s.last?.date),
    ),
    col('Last km', 100, (s) => _kmText(s.last?.km), numeric: true),
    col('Next due km', 110, (s) => _kmText(s.nextDueKm), numeric: true),
    col('Next due date', 110, (s) => _dayText(s.nextDueDate)),
    DataTableColumn(
      label: 'Latest status',
      width: 120,
      cellBuilder: (_, s) => s.last == null
          ? const Text('-')
          : DataTableStatusChip(label: serviceStatusLabel(s.last!.status), color: serviceStatusColor(s.last!.status)),
      compare: (a, b) => (a.last?.status ?? '').compareTo(b.last?.status ?? ''),
      exportValue: (s) => s.last == null ? '-' : serviceStatusLabel(s.last!.status),
    ),
    col('Pending', 90, (s) => '${s.pendingCount}', numeric: true, compare: (a, b) => a.pendingCount.compareTo(b.pendingCount)),
  ];
}

// ---------------- data: paged query, refs, events ----------------

const int kServiceDetailsPageSize = 100;
// Export pages through every matching row up to this many records.
const int kServiceExportCap = 3000;

// Cursor-paged service_records read, newest first. [vehicle] = the
// per-truck view (equality; needs the vehicleNumber + serviceDate index);
// otherwise only the date range narrows the query (a single-field range,
// no composite index) and truck / status / ownership / type / search are
// applied on the loaded rows.
class ServiceRecordsPager {
  final FirebaseFirestore db;
  final DateTime? start;
  final DateTime? end;
  final String? vehicle;
  final int pageSize;
  ServiceRecordsPager(this.db, {this.start, this.end, this.vehicle, this.pageSize = kServiceDetailsPageSize});

  final List<QueryDocumentSnapshot<Map<String, dynamic>>> docs = [];
  bool hasMore = true;
  bool _busy = false;

  Query<Map<String, dynamic>> _query() {
    Query<Map<String, dynamic>> q = db.collection('service_records');
    if (vehicle != null) q = q.where('vehicleNumber', isEqualTo: vehicle);
    if (start != null) q = q.where('serviceDate', isGreaterThanOrEqualTo: Timestamp.fromDate(start!));
    if (end != null) q = q.where('serviceDate', isLessThan: Timestamp.fromDate(end!));
    return q.orderBy('serviceDate', descending: true);
  }

  // Loads the next page; returns how many docs arrived.
  Future<int> loadMore() async {
    if (!hasMore || _busy) return 0;
    _busy = true;
    try {
      var q = _query();
      if (docs.isNotEmpty) q = q.startAfterDocument(docs.last);
      final snap = await q.limit(pageSize).get();
      docs.addAll(snap.docs);
      if (snap.docs.length < pageSize) hasMore = false;
      return snap.docs.length;
    } finally {
      _busy = false;
    }
  }

  // Export: keeps paging until done or [cap] docs are loaded. True when
  // the cap stopped it (more rows exist).
  Future<bool> loadAll({int cap = kServiceExportCap, void Function(int loaded)? onProgress}) async {
    while (hasMore && docs.length < cap) {
      final before = docs.length;
      await loadMore();
      onProgress?.call(docs.length);
      if (docs.length == before) break;
    }
    return hasMore;
  }
}

class ServiceDetailsRefs {
  final Map<String, TruckOwnership> ownershipByKey;
  final List<String> truckNumbers;
  final Map<String, ServiceScheduleInfo> schedules;
  final List<String> errors;
  const ServiceDetailsRefs(this.ownershipByKey, this.truckNumbers, this.schedules, this.errors);
  static const empty = ServiceDetailsRefs({}, [], {}, []);
}

// One read each of trucks and service_items. A failure leaves that part
// empty (Company/Private shows "Not set", next due "-") and is reported.
Future<ServiceDetailsRefs> loadServiceDetailsRefs(FirebaseFirestore db) async {
  final own = <String, TruckOwnership>{};
  final trucks = <String>[];
  final schedules = <String, ServiceScheduleInfo>{};
  final errors = <String>[];
  try {
    final snap = await db.collection('trucks').get();
    for (final doc in snap.docs) {
      final data = doc.data();
      final n = (data['truckNumber'] ?? '').toString().trim();
      if (n.isEmpty) continue;
      own[vehicleMatchKey(n)] = truckOwnership(data);
      trucks.add(n);
    }
  } catch (e) {
    errors.add('Trucks: $e');
  }
  try {
    final snap = await db.collection('service_items').get();
    for (final doc in snap.docs) {
      final data = doc.data();
      schedules[doc.id] = ServiceScheduleInfo(
        name: (data['name'] ?? '').toString(),
        intervalKm: ((data['intervalKm'] as num?) ?? 0).toDouble(),
        intervalDays: (data['intervalDays'] as num?)?.toInt(),
      );
    }
  } catch (e) {
    errors.add('Service schedules: $e');
  }
  trucks.sort();
  return ServiceDetailsRefs(own, trucks, schedules, errors);
}

class ServiceEvent {
  final String action;
  final String actorUid;
  final String actorName;
  final DateTime? at;
  final String summary;
  const ServiceEvent(this.action, this.actorUid, this.actorName, this.at, this.summary);
}

Future<List<ServiceEvent>> loadServiceEvents(FirebaseFirestore db, String recordId) async {
  final snap =
      await db.collection('service_records').doc(recordId).collection('events').orderBy('at').get();
  return [
    for (final doc in snap.docs)
      ServiceEvent(
        (doc.data()['action'] ?? '').toString(),
        (doc.data()['actorUid'] ?? '').toString(),
        (doc.data()['actorName'] ?? '').toString(),
        doc.data()['at'] is Timestamp ? (doc.data()['at'] as Timestamp).toDate() : null,
        (doc.data()['summary'] ?? '').toString(),
      ),
  ];
}

// ---------------- exports (pure) ----------------

class ServiceExportBundle {
  final TableExport table; // PDF / PNG
  final List<TableSheet> sheets; // Excel / CSV
  final List<String> headerLines; // top of Excel / CSV
  final bool capped;
  const ServiceExportBundle(this.table, this.sheets, this.headerLines, {this.capped = false});
}

// Every filter is listed (not only the narrowing ones) so the reader sees
// exactly which trucks / range / status the file covers.
List<String> describeServiceFilters({
  required String rangeLabel,
  required ServiceDetailFilters f,
  String? truck,
}) =>
    [
      'Trucks: ${truck ?? (f.trucks.isEmpty ? 'All trucks' : (f.trucks.toList()..sort()).join(', '))}',
      'Date range: $rangeLabel',
      'Status: ${f.status == kServiceFilterAll ? 'All' : serviceStatusLabel(f.status)}',
      if (truck == null) 'Ownership: ${truckOwnershipFilterLabel(f.ownership)}',
      'Service type: ${f.serviceType == kServiceFilterAll ? 'All' : f.serviceType}',
      if (f.search.trim().isNotEmpty) 'Search: "${f.search.trim()}"',
    ];

String _capNote(int n) => 'NOTE: export capped at $n records - narrow the date range for the rest.';

List<String> _totalsRow(List<String> headers, Iterable<ServiceDetailRow> rows) {
  final t = serviceDetailTotals(rows);
  final idx = headers.indexOf('Total cost');
  return [
    for (var i = 0; i < headers.length; i++)
      i == 0 ? 'TOTAL (${t.count})' : (i == idx ? formatServiceMoneyCents(t.totalCents) : ''),
  ];
}

TableExport _withHeader(TableExport e, {bool largePage = true}) => TableExport(
      title: e.title,
      generatedAt: e.generatedAt,
      generatedBy: e.generatedBy,
      filters: e.filters,
      headers: e.headers,
      rows: e.rows,
      sortDescription: e.sortDescription,
      dateRange: e.dateRange,
      extraHeaderLines: e.extraHeaderLines,
      timeZoneLabel: e.timeZoneLabel,
      sections: e.sections,
      largePage: largePage,
    );

// Current view: every column, the filtered rows, totals.
ServiceExportBundle buildServiceViewExport({
  required List<ServiceDetailRow> rows,
  required ServiceNameOf nameOf,
  required List<String> filters,
  required String generatedBy,
  required DateTime now,
  String title = 'Service Details',
  String? sortDescription,
  bool capped = false,
}) {
  final cols = serviceDetailColumns(nameOf: nameOf);
  final e = _withHeader(buildTableExport<ServiceDetailRow>(
    title: title,
    columns: cols,
    rows: rows,
    generatedBy: generatedBy,
    filters: filters,
    sortDescription: sortDescription,
    now: now,
    timeZoneLabel: kDailyCheckTimezone,
    extraHeaderLines: [
      'Totals: ${serviceTotalsText(rows)}',
      if (capped) _capNote(kServiceExportCap),
    ],
  ));
  return ServiceExportBundle(
    e,
    [TableSheet(name: 'Services', headers: e.headers, rows: [...e.rows, _totalsRow(e.headers, rows)])],
    e.headerLines,
    capped: capped,
  );
}

// All trucks, by truck: the truck summary table, then one section per
// truck (its rows + subtotal). Excel / CSV: "By truck" + "Services" (with
// the Truck column, sorted by truck).
ServiceExportBundle buildServiceByTruckExport({
  required List<ServiceDetailRow> rows,
  required ServiceNameOf nameOf,
  required List<String> filters,
  required String generatedBy,
  required DateTime now,
  bool capped = false,
}) {
  final summaries = buildServiceTruckSummaries(rows);
  final sumCols = serviceTruckSummaryColumns();
  final rowCols = serviceDetailColumns(nameOf: nameOf, includeTruck: false).where((c) => c.exportValue != null).toList();
  final sections = [
    for (final s in summaries)
      TableExportSection(
        title: '${s.truck} (${truckOwnershipLabel(s.ownership)}) - ${s.count} service${s.count == 1 ? '' : 's'}'
            ' - subtotal ${formatServiceMoneyCents(s.totalCents)}',
        lines: [
          'Subtotal: ${serviceTotalsText(s.rows)}',
          'Last service: ${_dayText(s.last?.date)} at ${_kmText(s.last?.km)} km   '
              'Next due: ${_kmText(s.nextDueKm)} km / ${_dayText(s.nextDueDate)}',
        ],
        tables: [
          TableExportSubTable(
            title: 'Services',
            headers: [for (final c in rowCols) c.label],
            rows: [
              for (final r in s.rows) [for (final c in rowCols) c.exportValue!(r)],
            ],
          ),
        ],
      ),
  ];
  final e = _withHeader(buildTableExport<ServiceTruckSummary>(
    title: 'Service Details - All trucks by truck',
    columns: sumCols,
    rows: summaries,
    generatedBy: generatedBy,
    filters: filters,
    now: now,
    timeZoneLabel: kDailyCheckTimezone,
    extraHeaderLines: [
      'Totals: ${serviceTotalsText(rows)} across ${summaries.length} truck${summaries.length == 1 ? '' : 's'}',
      if (capped) _capNote(kServiceExportCap),
    ],
    sections: sections,
  ));
  final allCols = serviceDetailColumns(nameOf: nameOf);
  final byTruck = [for (final s in summaries) ...s.rows];
  final allHeaders = [for (final c in allCols) c.label];
  final sumHeaders = e.headers;
  final totalIdx = sumHeaders.indexOf('Total cost');
  final countIdx = sumHeaders.indexOf('Services');
  final t = serviceDetailTotals(rows);
  return ServiceExportBundle(
    e,
    [
      TableSheet(name: 'By truck', headers: sumHeaders, rows: [
        ...e.rows,
        [
          for (var i = 0; i < sumHeaders.length; i++)
            i == 0
                ? 'TOTAL'
                : i == countIdx
                    ? '${t.count}'
                    : i == totalIdx
                        ? formatServiceMoneyCents(t.totalCents)
                        : '',
        ],
      ]),
      TableSheet(name: 'Services', headers: allHeaders, rows: [
        for (final r in byTruck) [for (final c in allCols) c.exportValue!(r)],
        _totalsRow(allHeaders, rows),
      ]),
    ],
    e.headerLines,
    capped: capped,
  );
}

const List<String> kServiceItemLineHeaders = ['Record', 'Date', 'Kind', 'Item', 'Reason', 'Note', 'Cost'];
const List<String> kServiceEventHeaders = ['Record', 'When', 'Action', 'By', 'Summary'];

List<List<String>> serviceItemLines(ServiceDetailRow r) => [
      for (final i in r.d.itemsDone) [_dash(r.recordNo), _dayText(r.date), 'Done', i.name, '-', _dash(i.note), '-'],
      for (final i in r.d.itemsNotDone)
        [_dash(r.recordNo), _dayText(r.date), 'NOT done', i.name, _dash(i.reason), _dash(i.note), '-'],
      for (final i in r.d.optionalItems)
        [_dash(r.recordNo), _dayText(r.date), 'Optional', i.name, '-', '-', formatServiceMoneyCents(i.costCents)],
    ];

String _eventBy(ServiceEvent ev, ServiceNameOf nameOf) =>
    nameOf(ev.actorUid.isEmpty ? null : ev.actorUid, ev.actorName.isEmpty ? null : ev.actorName);

// Per truck: its rows (all columns but Truck), then one section per record
// with every field, item lines, optional items and approval history.
ServiceExportBundle buildServiceTruckExport({
  required String truck,
  required List<ServiceDetailRow> rows,
  required ServiceNameOf nameOf,
  required Map<String, List<ServiceEvent>?> eventsById,
  required List<String> filters,
  required String generatedBy,
  required DateTime now,
  bool capped = false,
}) {
  final cols = serviceDetailColumns(nameOf: nameOf, includeTruck: false);
  final due = serviceNextDue(rows);
  final ownership = rows.isEmpty ? TruckOwnership.notSet : rows.first.ownership;
  final sections = <TableExportSection>[];
  for (final r in rows) {
    final events = eventsById[r.id];
    sections.add(TableExportSection(
      title: 'SERVICE ${_dash(r.recordNo)} - ${_dash(r.truck)} - ${r.serviceType}',
      lines: [
        'Date: ${_dayText(r.date)}   Status: ${serviceStatusLabel(r.status)}   Km: ${_kmText(r.km)}'
            '   Milestone: ${_kmText(r.d.milestoneKm)}   Late by: ${r.d.lateKm ?? '-'} km',
        'Next due: ${_kmText(r.nextDueKm)} km / ${_dayText(r.nextDueDate)}',
        'Garage / technician: ${_dash(r.garage)}${r.d.garageContact.isEmpty ? '' : ' (${r.d.garageContact})'}',
        'Submitted by: ${serviceSubmittedBy(r, nameOf)} at ${_dateTimeText(r.d.submittedAt)}',
        'Approved / decided by: ${serviceDecidedBy(r, nameOf)} at ${_dateTimeText(r.d.decidedAt)}',
        'Approval / return note: ${_dash(r.approvalNote)}',
        'Notes: ${r.d.note.isEmpty ? 'None' : r.d.note}',
        'Tests / checks: $kServiceTestsNone (the service form has no test fields)',
        'Photos: ${r.d.photos.length}   Voice notes: ${r.d.voices.length}',
        'Optional items total: ${formatServiceMoneyCents(r.d.optionalTotalCents)}   Total cost: ${formatServiceMoneyCents(r.totalCents)}',
      ],
      tables: [
        TableExportSubTable(
          title: 'Item lines',
          headers: const ['Kind', 'Item', 'Reason', 'Note', 'Cost'],
          rows: [for (final l in serviceItemLines(r)) l.sublist(2)],
        ),
        TableExportSubTable(
          title: 'Approval history',
          headers: const ['When', 'Action', 'By', 'Summary'],
          emptyText: events == null ? 'Could not be loaded' : 'None',
          rows: [
            for (final ev in events ?? const <ServiceEvent>[])
              [_dateTimeText(ev.at), ev.action, _eventBy(ev, nameOf), _dash(ev.summary)],
          ],
        ),
      ],
    ));
  }
  final e = _withHeader(buildTableExport<ServiceDetailRow>(
    title: 'Service Details - $truck',
    columns: cols,
    rows: rows,
    generatedBy: generatedBy,
    filters: filters,
    now: now,
    timeZoneLabel: kDailyCheckTimezone,
    extraHeaderLines: [
      'Truck: $truck (${truckOwnershipLabel(ownership)})',
      'Totals: ${serviceTotalsText(rows)}   Last service: ${_dayText(rows.isEmpty ? null : rows.first.date)}'
          '   Next due: ${_kmText(due.km)} km / ${_dayText(due.date)}',
      if (capped) _capNote(kServiceExportCap),
    ],
    sections: sections,
  ));
  return ServiceExportBundle(
    e,
    [
      TableSheet(name: 'Services', headers: e.headers, rows: [...e.rows, _totalsRow(e.headers, rows)]),
      TableSheet(name: 'Items', headers: kServiceItemLineHeaders, rows: [for (final r in rows) ...serviceItemLines(r)]),
      TableSheet(name: 'Approval history', headers: kServiceEventHeaders, rows: [
        for (final r in rows)
          for (final ev in eventsById[r.id] ?? const <ServiceEvent>[])
            [_dash(r.recordNo), _dateTimeText(ev.at), ev.action, _eventBy(ev, nameOf), _dash(ev.summary)],
      ]),
    ],
    e.headerLines,
    capped: capped,
  );
}

// ---------------- screen ----------------

bool canViewServiceDetails(Map<String, dynamic>? userData) => hasRepairPerm(userData, kPermServiceView);

class ServiceDetailsScreen extends StatefulWidget {
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final DateTime Function()? nowOverride;
  final int pageSize;
  const ServiceDetailsScreen({
    super.key,
    this.firestoreOverride,
    this.currentUidOverride,
    this.nowOverride,
    this.pageSize = kServiceDetailsPageSize,
  });

  // Tests: receives the built export instead of a file / share sheet.
  @visibleForTesting
  static Future<void> Function(String format, ServiceExportBundle bundle)? deliverOverride;

  @override
  State<ServiceDetailsScreen> createState() => _ServiceDetailsScreenState();
}

const double kServiceDetailsPhoneWidth = 600;

class _ServiceDetailsScreenState extends State<ServiceDetailsScreen> with SingleTickerProviderStateMixin {
  FirebaseFirestore get _db => widget.firestoreOverride ?? FirebaseFirestore.instance;
  DateTime _now() => widget.nowOverride?.call() ?? DateTime.now();

  late final TabController _tabs = TabController(length: 3, vsync: this);
  late final Future<bool> _permFuture = _loadPerm();
  late final UserDirectory _users = UserDirectory.of(db: widget.firestoreOverride);
  final _searchController = TextEditingController();
  final _table = DataTableController<ServiceDetailRow>();
  final _summaryTable = DataTableController<ServiceTruckSummary>();

  ServiceDetailsRefs _refs = ServiceDetailsRefs.empty;
  ServiceRangePreset _preset = ServiceRangePreset.thisMonth;
  DateTime? _customFrom, _customTo;
  ServiceDetailFilters _f = const ServiceDetailFilters();

  ServiceRecordsPager? _pager;
  bool _loading = false;
  Object? _error;

  String? _truck;
  ServiceRecordsPager? _truckPager;
  bool _truckLoading = false;
  Object? _truckError;

  int _tabIndex = 0;

  ServiceDateRange get _range => serviceDateRange(_preset, _now(), from: _customFrom, to: _customTo);

  Future<bool> _loadPerm() async {
    final uid = widget.currentUidOverride ?? FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return false;
    final doc = await _db.collection('users').doc(uid).get();
    final ok = canViewServiceDetails(doc.data());
    if (ok) {
      unawaited(_loadRefs());
      unawaited(_reload());
    }
    return ok;
  }

  void _onUsersChanged() {
    if (mounted) setState(() {});
  }

  void _onTab() {
    if (_tabs.index != _tabIndex && mounted) setState(() => _tabIndex = _tabs.index);
  }

  @override
  void initState() {
    super.initState();
    _users.version.addListener(_onUsersChanged);
    _tabs.addListener(_onTab);
  }

  @override
  void dispose() {
    _users.version.removeListener(_onUsersChanged);
    _tabs.removeListener(_onTab);
    _tabs.dispose();
    _searchController.dispose();
    _filterTick.dispose();
    super.dispose();
  }

  String _nameOf(String? uid, String? stored) => _users.nameOf(uid, storedName: stored);

  Future<void> _loadRefs() async {
    final refs = await loadServiceDetailsRefs(_db);
    if (mounted) setState(() => _refs = refs);
  }

  Future<void> _reload() async {
    final r = _range;
    final pager = ServiceRecordsPager(_db, start: r.start, end: r.end, pageSize: widget.pageSize);
    setState(() {
      _pager = pager;
      _loading = true;
      _error = null;
    });
    await _page(pager);
  }

  Future<void> _page(ServiceRecordsPager pager) async {
    if (mounted) setState(() => _loading = true);
    Object? err;
    try {
      await pager.loadMore();
    } catch (e) {
      debugPrint('ServiceDetailsScreen: load error: $e');
      err = e;
    }
    if (!mounted || pager != _pager) return;
    setState(() {
      _loading = false;
      _error = err;
    });
  }

  Future<void> _openTruck(String truck) async {
    final pager = ServiceRecordsPager(_db, vehicle: truck, pageSize: widget.pageSize);
    setState(() {
      _truck = truck;
      _truckPager = pager;
      _truckError = null;
    });
    if (_tabs.index != 2) _tabs.animateTo(2);
    await _truckPage(pager);
  }

  Future<void> _truckPage(ServiceRecordsPager pager) async {
    if (mounted) setState(() => _truckLoading = true);
    Object? err;
    try {
      await pager.loadMore();
    } catch (e) {
      debugPrint('ServiceDetailsScreen: truck load error: $e');
      err = e;
    }
    if (!mounted || pager != _truckPager) return;
    setState(() {
      _truckLoading = false;
      _truckError = err;
    });
  }

  List<ServiceDetailRow> _rowsOf(ServiceRecordsPager? p) => [
        for (final doc in p?.docs ?? const <QueryDocumentSnapshot<Map<String, dynamic>>>[])
          buildServiceDetailRow(doc.id, doc.data(),
              ownershipByKey: _refs.ownershipByKey, schedules: _refs.schedules),
      ];

  List<ServiceDetailRow> get _allRows => filterServiceDetailRows(_rowsOf(_pager), _f);

  // Per truck: full history (no date range); truck / ownership filters
  // don't apply, status / type / search do.
  List<ServiceDetailRow> get _perTruckRows => filterServiceDetailRows(
      _rowsOf(_truckPager), _f.copyWith(trucks: const {}, ownership: TruckOwnershipFilter.all));

  List<String> get _typeOptions {
    final s = <String>{
      for (final r in _rowsOf(_pager)) r.serviceType,
      for (final r in _rowsOf(_truckPager)) r.serviceType,
      for (final sc in _refs.schedules.values)
        if (sc.name.isNotEmpty) sc.name,
    }.toList()
      ..sort();
    return s;
  }

  List<String> get _truckOptions {
    final keys = <String>{};
    final out = <String>[];
    for (final t in [..._refs.truckNumbers, for (final r in _rowsOf(_pager)) r.truck]) {
      if (t.isEmpty || !keys.add(vehicleMatchKey(t))) continue;
      out.add(t);
    }
    return out..sort();
  }

  void _setFilters(ServiceDetailFilters f) => setState(() => _f = f);

  Future<void> _pickPreset(ServiceRangePreset p) async {
    if (p == ServiceRangePreset.custom) {
      final now = colomboWallClock(_now());
      final picked = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2020),
        lastDate: DateTime(now.year + 1, 12, 31),
        initialDateRange: _customFrom == null ? null : DateTimeRange(start: _customFrom!, end: _customTo!),
      );
      if (picked == null || !mounted) return;
      _customFrom = picked.start;
      _customTo = picked.end;
    }
    setState(() => _preset = p);
    await _reload();
  }

  Future<void> _pickTrucks() async {
    final picked = await showDialog<Set<String>>(
      context: context,
      builder: (_) => _TruckMultiPicker(options: _truckOptions, selected: _f.trucks),
    );
    if (picked != null && mounted) _setFilters(_f.copyWith(trucks: picked));
  }

  Future<void> _pickSingleTruck() async {
    final picked = await showDialog<Set<String>>(
      context: context,
      builder: (_) => _TruckMultiPicker(options: _truckOptions, selected: {?_truck}, single: true),
    );
    if (picked != null && picked.isNotEmpty && mounted) await _openTruck(picked.first);
  }

  void _openDetail(ServiceDetailRow r) => showServiceDetailSheet(
        context,
        r,
        db: _db,
        nameOf: _nameOf,
        currentUidOverride: widget.currentUidOverride,
        firestoreOverride: widget.firestoreOverride,
      );

  // ---- export ----

  Future<void> _export(String value) async {
    final parts = value.split(':');
    final scope = parts[0], format = parts[1];
    final messenger = ScaffoldMessenger.maybeOf(context);
    final nav = Navigator.of(context, rootNavigator: true);
    final progress = ValueNotifier<String>('Preparing export…');
    var dialogOpen = true;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          key: const ValueKey('svc-export-progress'),
          content: Row(
            children: [
              const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
              const SizedBox(width: 16),
              Expanded(child: ValueListenableBuilder<String>(valueListenable: progress, builder: (_, v, _) => Text(v))),
            ],
          ),
        ),
      ),
    ).whenComplete(() => dialogOpen = false));
    void closeDialog() {
      if (dialogOpen) {
        dialogOpen = false;
        nav.pop();
      }
    }

    try {
      final truckScope = scope == 'truck';
      final pager = truckScope ? _truckPager : _pager;
      if (pager == null) throw StateError('Nothing loaded yet.');
      final capped = await pager.loadAll(onProgress: (n) => progress.value = 'Loading records… $n');
      if (mounted) setState(() {});
      final generatedBy = await currentUserExportLabel(db: widget.firestoreOverride, uid: widget.currentUidOverride);
      final now = colomboWallClock(_now());
      final ServiceExportBundle bundle;
      if (truckScope) {
        final rows = _perTruckRows;
        progress.value = 'Loading approval history… 0 / ${rows.length}';
        var done = 0;
        final events = await mapWithConcurrencyLimit<ServiceDetailRow, List<ServiceEvent>?>(rows, 4, (r) async {
          List<ServiceEvent>? ev;
          try {
            ev = await loadServiceEvents(_db, r.id);
          } catch (e) {
            debugPrint('ServiceDetails export: events ${r.id}: $e');
          }
          progress.value = 'Loading approval history… ${++done} / ${rows.length}';
          return ev;
        });
        bundle = buildServiceTruckExport(
          truck: _truck!,
          rows: rows,
          nameOf: _nameOf,
          eventsById: {for (var i = 0; i < rows.length; i++) rows[i].id: events[i]},
          filters: describeServiceFilters(rangeLabel: 'All dates (full history)', f: _f, truck: _truck),
          generatedBy: generatedBy,
          now: now,
          capped: capped,
        );
      } else {
        final filters = describeServiceFilters(rangeLabel: _range.label, f: _f);
        final rows = _allRows..sort(compareServiceRowsNewestFirst);
        bundle = scope == 'trucks'
            ? buildServiceByTruckExport(
                rows: rows, nameOf: _nameOf, filters: filters, generatedBy: generatedBy, now: now, capped: capped)
            : buildServiceViewExport(
                rows: _table.isAttached && _table.sortedRows.length == rows.length ? _table.sortedRows : rows,
                sortDescription: _table.sortDescription,
                nameOf: _nameOf,
                filters: filters,
                generatedBy: generatedBy,
                now: now,
                capped: capped,
              );
      }
      progress.value = 'Building file…';
      final override = ServiceDetailsScreen.deliverOverride;
      if (override != null) {
        await override(format, bundle);
      } else {
        closeDialog();
        switch (format) {
          case 'pdf':
            await exportTablePdf(bundle.table);
          case 'png':
            await exportTablePng(bundle.table);
          case 'xlsx':
            await exportTableXlsx(bundle.table.fileName('xlsx'), bundle.sheets, headerLines: bundle.headerLines);
          case 'csv':
            await exportTableCsv(bundle.table.fileName('csv'), bundle.sheets, headerLines: bundle.headerLines);
        }
      }
      closeDialog();
      if (capped) {
        messenger?.showSnackBar(SnackBar(
          key: const ValueKey('svc-export-capped'),
          content: Text('Export capped at $kServiceExportCap records — narrow the date range for the rest.'),
        ));
      }
    } catch (e) {
      debugPrint('ServiceDetails export failed: $e');
      closeDialog();
      messenger?.showSnackBar(SnackBar(content: Text('Export failed: $e')));
    } finally {
      progress.dispose();
    }
  }

  List<PopupMenuEntry<String>> _exportItems() {
    PopupMenuItem<String> item(String value, IconData icon, String text) => PopupMenuItem(
          key: ValueKey('svc-export-$value'),
          value: value,
          child: ListTile(dense: true, leading: Icon(icon), title: Text(text)),
        );
    if (_tabIndex == 2) {
      return [
        item('truck:pdf', Icons.picture_as_pdf_outlined, 'PDF (with items)'),
        item('truck:xlsx', Icons.grid_on_outlined, 'Excel (with items)'),
        item('truck:csv', Icons.description_outlined, 'CSV (with items)'),
        item('truck:png', Icons.image_outlined, 'Image (PNG)'),
      ];
    }
    return [
      item('view:pdf', Icons.picture_as_pdf_outlined, 'PDF — current view'),
      item('view:png', Icons.image_outlined, 'Image (PNG) — current view'),
      item('view:xlsx', Icons.grid_on_outlined, 'Excel — current view'),
      item('view:csv', Icons.description_outlined, 'CSV — current view'),
      const PopupMenuDivider(),
      item('trucks:pdf', Icons.picture_as_pdf_outlined, 'PDF — all trucks, by truck'),
      item('trucks:xlsx', Icons.grid_on_outlined, 'Excel — all trucks, by truck'),
      item('trucks:csv', Icons.description_outlined, 'CSV — all trucks, by truck'),
    ];
  }

  Widget _exportButton() {
    final disabled = _tabIndex == 2 && _truck == null;
    return PopupMenuButton<String>(
      key: const ValueKey('svc-export'),
      tooltip: 'Export',
      enabled: !disabled,
      onSelected: _export,
      itemBuilder: (_) => _exportItems(),
      child: _FilterChipBox(
        icon: Icons.file_download_outlined,
        text: 'EXPORT',
        bold: true,
        muted: disabled,
      ),
    );
  }

  // ---- filter controls ----

  List<Widget> _filterControls() {
    final f = _f;
    final perTruck = _tabIndex == 2;
    return [
      if (!perTruck)
        PopupMenuButton<ServiceRangePreset>(
          key: const ValueKey('svc-filter-range'),
          tooltip: 'Date range',
          onSelected: _pickPreset,
          itemBuilder: (_) => [
            for (final p in ServiceRangePreset.values)
              PopupMenuItem(key: ValueKey('svc-range-${p.name}'), value: p, child: Text(kServiceRangeLabels[p]!)),
          ],
          child: _FilterChipBox(icon: Icons.date_range, text: _range.shortLabel, active: true),
        ),
      if (!perTruck)
        InkWell(
          key: const ValueKey('svc-filter-trucks'),
          borderRadius: BorderRadius.circular(AppRadius.button),
          onTap: _pickTrucks,
          child: _FilterChipBox(
            icon: Icons.local_shipping_outlined,
            text: f.trucks.isEmpty
                ? 'All trucks'
                : (f.trucks.length == 1 ? f.trucks.first : '${f.trucks.length} trucks'),
            active: f.trucks.isNotEmpty,
          ),
        ),
      PopupMenuButton<String>(
        key: const ValueKey('svc-filter-status'),
        tooltip: 'Status',
        onSelected: (v) => _setFilters(f.copyWith(status: v)),
        itemBuilder: (_) => [
          for (final s in [
            kServiceFilterAll,
            ServiceRecordStatus.submitted,
            ServiceRecordStatus.approved,
            ServiceRecordStatus.returned
          ])
            PopupMenuItem(
              key: ValueKey('svc-status-$s'),
              value: s,
              child: Text(s == kServiceFilterAll ? 'All statuses' : serviceStatusLabel(s)),
            ),
        ],
        child: _FilterChipBox(
          icon: Icons.flag_outlined,
          text: f.status == kServiceFilterAll ? 'All statuses' : serviceStatusLabel(f.status),
          active: f.status != kServiceFilterAll,
        ),
      ),
      if (!perTruck)
        PopupMenuButton<TruckOwnershipFilter>(
          key: const ValueKey('svc-filter-owner'),
          tooltip: 'Company / Private',
          onSelected: (v) => _setFilters(f.copyWith(ownership: v)),
          itemBuilder: (_) => [
            for (final o in [
              TruckOwnershipFilter.all,
              TruckOwnershipFilter.company,
              TruckOwnershipFilter.private,
              TruckOwnershipFilter.notSet
            ])
              PopupMenuItem(
                key: ValueKey('svc-owner-${o.name}'),
                value: o,
                child: Text(o == TruckOwnershipFilter.all ? 'Company + Private' : truckOwnershipFilterLabel(o)),
              ),
          ],
          child: _FilterChipBox(
            icon: Icons.apartment_outlined,
            text: f.ownership == TruckOwnershipFilter.all ? 'Company + Private' : truckOwnershipFilterLabel(f.ownership),
            active: f.ownership != TruckOwnershipFilter.all,
          ),
        ),
      PopupMenuButton<String>(
        key: const ValueKey('svc-filter-type'),
        tooltip: 'Service type',
        onSelected: (v) => _setFilters(f.copyWith(serviceType: v)),
        itemBuilder: (_) => [
          const PopupMenuItem(key: ValueKey('svc-type-ALL'), value: kServiceFilterAll, child: Text('All service types')),
          for (final t in _typeOptions) PopupMenuItem(key: ValueKey('svc-type-$t'), value: t, child: Text(t)),
        ],
        child: _FilterChipBox(
          icon: Icons.build_outlined,
          text: f.serviceType == kServiceFilterAll ? 'All service types' : f.serviceType,
          active: f.serviceType != kServiceFilterAll,
        ),
      ),
    ];
  }

  Widget _searchField() => SizedBox(
        height: 40,
        child: TextField(
          key: const ValueKey('svc-search'),
          controller: _searchController,
          decoration: const InputDecoration(
            hintText: 'Search truck, record, garage, item…',
            prefixIcon: Icon(Icons.search, size: 20),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(vertical: 8, horizontal: 8),
          ),
          onChanged: (v) => _setFilters(_f.copyWith(search: v)),
        ),
      );

  Future<void> _openFiltersSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (ctx, setSheet) {
          // Rebuild the sheet whenever a filter changes on the screen.
          return _SheetRebuilder(
            listenable: _filterTick,
            builder: () => SafeArea(
              child: SingleChildScrollView(
                key: const ValueKey('svc-filters-sheet'),
                padding: const EdgeInsets.fromLTRB(AppSpacing.md, 0, AppSpacing.md, AppSpacing.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Filters', style: AppText.section),
                    const SizedBox(height: AppSpacing.sm),
                    Wrap(spacing: AppSpacing.sm, runSpacing: AppSpacing.sm, children: _filterControls()),
                    const SizedBox(height: AppSpacing.md),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key: const ValueKey('svc-filters-clear'),
                        onPressed: () {
                          _searchController.clear();
                          _setFilters(const ServiceDetailFilters());
                        },
                        child: const Text('CLEAR FILTERS'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  final ValueNotifier<int> _filterTick = ValueNotifier(0);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _filterTick.value++;
  }

  Widget _filterBar(bool phone) {
    if (phone) {
      final n = _f.activeCount;
      return Padding(
        padding: const EdgeInsets.fromLTRB(AppSpacing.md, AppSpacing.sm, AppSpacing.md, AppSpacing.sm),
        child: Row(
          children: [
            Expanded(child: _searchField()),
            const SizedBox(width: AppSpacing.sm),
            InkWell(
              key: const ValueKey('svc-filters-button'),
              borderRadius: BorderRadius.circular(AppRadius.button),
              onTap: _openFiltersSheet,
              child: _FilterChipBox(icon: Icons.tune, text: n == 0 ? 'Filters' : 'Filters ($n)', active: n > 0),
            ),
            const SizedBox(width: AppSpacing.sm),
            _exportButton(),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.md, AppSpacing.sm, AppSpacing.md, AppSpacing.sm),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey('svc-filter-row'),
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final w in _filterControls()) ...[w, const SizedBox(width: AppSpacing.sm)],
                ],
              ),
            ),
          ),
          SizedBox(width: 220, child: _searchField()),
          const SizedBox(width: AppSpacing.sm),
          _exportButton(),
        ],
      ),
    );
  }

  // ---- tab bodies ----

  // Header widgets + a list that takes the rest of the height; below
  // ~360 px the whole tab scrolls with the list at a fixed height instead.
  // [shortBelow]: the per-truck tab's header card is taller, so it
  // switches to the scrolling layout sooner.
  Widget _tabBody({required List<Widget> header, required Widget list, Widget? footer, double shortBelow = 360}) {
    return LayoutBuilder(builder: (context, c) {
      if (c.maxHeight < shortBelow) {
        return SingleChildScrollView(
          key: const ValueKey('svc-short-scroll'),
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [...header, SizedBox(height: 320, child: list), ?footer],
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [...header, Expanded(child: list), ?footer],
        ),
      );
    });
  }

  Widget _totalsBar(List<ServiceDetailRow> rows, ServiceRecordsPager? pager, {String? extra}) {
    final loaded = pager?.docs.length ?? 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Wrap(
        spacing: AppSpacing.md,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(serviceTotalsText(rows),
              key: const ValueKey('svc-totals'), style: AppText.body.copyWith(fontWeight: FontWeight.w700)),
          Text(
            [
              ?extra,
              '$loaded loaded${(pager?.hasMore ?? false) ? ' · more available' : ''}',
            ].join(' · '),
            key: const ValueKey('svc-loaded'),
            style: AppText.caption,
          ),
        ],
      ),
    );
  }

  Widget? _loadMoreFooter(ServiceRecordsPager? pager, bool loading, VoidCallback onMore) {
    if (pager == null || !pager.hasMore || pager.docs.isEmpty) return null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Center(
        child: loading
            ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
            : OutlinedButton.icon(
                key: const ValueKey('svc-load-more'),
                onPressed: onMore,
                icon: const Icon(Icons.expand_more),
                label: const Text('LOAD MORE'),
              ),
      ),
    );
  }

  Widget _rowsView(List<ServiceDetailRow> rows, bool phone, {required bool includeTruck, required Widget empty}) {
    if (rows.isEmpty) return empty;
    if (phone) {
      return ListView.separated(
        key: const ValueKey('svc-card-list'),
        itemCount: rows.length,
        separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
        itemBuilder: (_, i) => _ServiceRowCard(row: rows[i], showTruck: includeTruck, onTap: () => _openDetail(rows[i])),
      );
    }
    return DataTableView<ServiceDetailRow>(
      key: ValueKey('svc-table-$includeTruck'),
      rows: rows,
      columns: serviceDetailColumns(nameOf: _nameOf, includeTruck: includeTruck),
      controller: includeTruck ? _table : null,
      initialSortColumn: 0,
      initialSortAscending: false,
      pageSize: 50,
      rowKey: (r) => r.id,
      resetPageKey: '${_f.status}|${_f.ownership}|${_f.serviceType}|${_f.search}|${_f.trucks.join(',')}|$_preset',
      onRowTap: _openDetail,
    );
  }

  Widget _errorBanner(Object e, VoidCallback retry) => Container(
        key: const ValueKey('svc-load-error'),
        margin: const EdgeInsets.only(bottom: AppSpacing.sm),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm),
        decoration: BoxDecoration(color: AppColors.dangerBg, borderRadius: BorderRadius.circular(AppRadius.button)),
        child: Row(
          children: [
            const Icon(Icons.error_outline, color: AppColors.danger, size: 18),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: Text('Could not load: $e', maxLines: 3, overflow: TextOverflow.ellipsis)),
            TextButton(key: const ValueKey('svc-retry'), onPressed: retry, child: const Text('RETRY')),
          ],
        ),
      );

  Widget _allTab(bool phone) {
    final pager = _pager;
    if (pager == null || (_loading && pager.docs.isEmpty && _error == null)) return const LoadingState();
    final rows = _allRows;
    return _tabBody(
      header: [
        if (_error != null) _errorBanner(_error!, () => pager.docs.isEmpty ? _reload() : _page(pager)),
        if (_refs.errors.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(_refs.errors.join(' · '), style: AppText.caption.copyWith(color: AppColors.danger)),
          ),
        _totalsBar(rows, pager),
      ],
      list: _rowsView(
        rows,
        phone,
        includeTruck: true,
        empty: EmptyState(
          icon: Icons.build_circle_outlined,
          title: pager.docs.isEmpty ? 'NO SERVICES IN THIS DATE RANGE' : 'NO SERVICES MATCH THESE FILTERS',
        ),
      ),
      footer: _loadMoreFooter(pager, _loading, () => _page(pager)),
    );
  }

  Widget _summaryTab(bool phone) {
    final pager = _pager;
    if (pager == null || (_loading && pager.docs.isEmpty && _error == null)) return const LoadingState();
    final rows = _allRows;
    final summaries = buildServiceTruckSummaries(rows);
    final Widget list;
    if (summaries.isEmpty) {
      list = const EmptyState(icon: Icons.local_shipping_outlined, title: 'NO SERVICES MATCH THESE FILTERS');
    } else if (phone) {
      list = ListView.separated(
        key: const ValueKey('svc-summary-cards'),
        itemCount: summaries.length,
        separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
        itemBuilder: (_, i) {
          final s = summaries[i];
          return AppCard(
            key: ValueKey('svc-summary-card-${s.truck}'),
            padding: const EdgeInsets.all(AppSpacing.md),
            onTap: () => _openTruck(s.truck),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Expanded(
                    child: Text(s.truck,
                        style: AppText.body.copyWith(fontWeight: FontWeight.w700), overflow: TextOverflow.ellipsis),
                  ),
                  Text(formatServiceMoneyCents(s.totalCents), style: AppText.body.copyWith(fontWeight: FontWeight.w700)),
                ]),
                const SizedBox(height: 4),
                Text(
                  '${truckOwnershipLabel(s.ownership)} · ${s.count} service${s.count == 1 ? '' : 's'}'
                  ' · last ${_dayText(s.last?.date)} · next due ${_kmText(s.nextDueKm)} km',
                  style: AppText.caption,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          );
        },
      );
    } else {
      list = DataTableView<ServiceTruckSummary>(
        key: const ValueKey('svc-summary-table'),
        rows: summaries,
        columns: serviceTruckSummaryColumns(),
        controller: _summaryTable,
        rowKey: (s) => s.truck,
        onRowTap: (s) => _openTruck(s.truck),
      );
    }
    return _tabBody(
      header: [
        if (_error != null) _errorBanner(_error!, () => _page(pager)),
        _totalsBar(rows, pager,
            extra: '${summaries.length} truck${summaries.length == 1 ? '' : 's'}'
                '${pager.hasMore ? ' (from loaded rows — LOAD MORE for the rest)' : ''}'),
      ],
      list: list,
      footer: _loadMoreFooter(pager, _loading, () => _page(pager)),
    );
  }

  Widget _stat(String label, String value, String key) => Container(
        key: ValueKey('svc-truck-stat-$key'),
        constraints: const BoxConstraints(minWidth: 130),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm),
        decoration: BoxDecoration(color: AppColors.background, borderRadius: BorderRadius.circular(AppRadius.button)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label.toUpperCase(), style: AppText.caption.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(value, style: AppText.body.copyWith(fontWeight: FontWeight.w700)),
          ],
        ),
      );

  Widget _perTruckTab(bool phone) {
    final pick = Align(
      alignment: Alignment.centerLeft,
      child: OutlinedButton.icon(
        key: const ValueKey('svc-per-truck-pick'),
        onPressed: _pickSingleTruck,
        icon: const Icon(Icons.local_shipping_outlined),
        label: Text(_truck ?? 'Pick a truck'),
      ),
    );
    if (_truck == null) {
      return _tabBody(
        header: [const SizedBox(height: AppSpacing.sm), pick],
        list: const EmptyState(
          icon: Icons.local_shipping_outlined,
          title: 'PICK A TRUCK',
          hint: 'Or tap a truck on the BY TRUCK tab',
        ),
      );
    }
    final pager = _truckPager!;
    if (_truckLoading && pager.docs.isEmpty && _truckError == null) return const LoadingState();
    final rows = _perTruckRows;
    final all = _rowsOf(pager)..sort(compareServiceRowsNewestFirst);
    final due = serviceNextDue(all);
    final last = all.isEmpty ? null : all.first;
    final ownership = all.isEmpty
        ? (_refs.ownershipByKey[vehicleMatchKey(_truck!)] ?? TruckOwnership.notSet)
        : all.first.ownership;
    final header = AppCard(
      key: const ValueKey('svc-truck-header'),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$_truck · ${truckOwnershipLabel(ownership)} · full history (all dates)',
              style: AppText.caption, maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              _stat('Services', '${all.length}${pager.hasMore ? '+' : ''}', 'count'),
              _stat('Total cost', formatServiceMoneyCents(serviceDetailTotals(all).totalCents), 'total'),
              _stat('Last service', last == null ? '-' : '${_dayText(last.date)} · ${_kmText(last.km)} km', 'last'),
              _stat('Next due', '${_kmText(due.km)} km · ${_dayText(due.date)}', 'next'),
            ],
          ),
        ],
      ),
    );
    return _tabBody(
      header: [
        const SizedBox(height: AppSpacing.sm),
        pick,
        const SizedBox(height: AppSpacing.sm),
        if (_truckError != null) _errorBanner(_truckError!, () => _truckPage(pager)),
        header,
        const SizedBox(height: AppSpacing.sm),
        _totalsBar(rows, pager),
      ],
      shortBelow: 600,
      list: _rowsView(
        rows,
        phone,
        includeTruck: false,
        empty: EmptyState(
          icon: Icons.history,
          title: all.isEmpty ? 'NO SERVICE RECORDS FOR $_truck' : 'NO SERVICES MATCH THESE FILTERS',
        ),
      ),
      footer: _loadMoreFooter(pager, _truckLoading, () => _truckPage(pager)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<bool>(
      future: _permFuture,
      builder: (context, perm) {
        if (perm.connectionState != ConnectionState.done) {
          return TruckRepairScaffold(
            firestoreOverride: widget.firestoreOverride,
            currentUidOverride: widget.currentUidOverride,
            body: const LoadingState(),
          );
        }
        if (perm.data != true) {
          return TruckRepairScaffold(
            firestoreOverride: widget.firestoreOverride,
            currentUidOverride: widget.currentUidOverride,
            body: const EmptyState(
              key: ValueKey('svc-no-access'),
              icon: Icons.lock_outline,
              title: 'NO ACCESS',
              hint: 'NEEDS THE SERVICE_VIEW PERMISSION',
            ),
          );
        }
        return TruckRepairScaffold(
          firestoreOverride: widget.firestoreOverride,
          currentUidOverride: widget.currentUidOverride,
          appBar: AppBar(
            title: const Text('Service Details'),
            backgroundColor: AppColors.navy,
            foregroundColor: Colors.white,
            bottom: TabBar(
              controller: _tabs,
              // Three short tabs fit a 390 px phone; fixed so none hides.
              isScrollable: false,
              labelColor: Colors.white,
              unselectedLabelColor: Colors.white70,
              indicatorColor: Colors.white,
              tabs: const [
                Tab(key: ValueKey('svc-tab-all'), text: 'ALL TRUCKS'),
                Tab(key: ValueKey('svc-tab-summary'), text: 'BY TRUCK'),
                Tab(key: ValueKey('svc-tab-truck'), text: 'PER TRUCK'),
              ],
            ),
          ),
          body: LayoutBuilder(builder: (context, c) {
            final phone = c.maxWidth < kServiceDetailsPhoneWidth;
            final content = TabBarView(
              controller: _tabs,
              children: [
                _FadeIn(child: _allTab(phone)),
                _FadeIn(child: _summaryTab(phone)),
                _FadeIn(child: _perTruckTab(phone)),
              ],
            );
            if (c.maxHeight < 300) {
              return SingleChildScrollView(
                child: Column(children: [_filterBar(phone), SizedBox(height: 380, child: content)]),
              );
            }
            return Column(children: [_filterBar(phone), Expanded(child: content)]);
          }),
        );
      },
    );
  }
}

class _SheetRebuilder extends StatelessWidget {
  final ValueNotifier<int> listenable;
  final Widget Function() builder;
  const _SheetRebuilder({required this.listenable, required this.builder});
  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<int>(valueListenable: listenable, builder: (_, _, _) => builder());
}

class _FadeIn extends StatelessWidget {
  final Widget child;
  const _FadeIn({required this.child});
  @override
  Widget build(BuildContext context) {
    final d = fuelDur(context, 220);
    if (d == Duration.zero) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: d,
      curve: kFuelCurve,
      builder: (_, v, c) => Opacity(opacity: v, child: c),
      child: child,
    );
  }
}

class _FilterChipBox extends StatelessWidget {
  final IconData icon;
  final String text;
  final bool active;
  final bool bold;
  final bool muted;
  const _FilterChipBox({required this.icon, required this.text, this.active = false, this.bold = false, this.muted = false});
  @override
  Widget build(BuildContext context) {
    final fg = muted ? AppColors.textMuted : (active ? AppColors.primary : AppColors.navy);
    return Container(
      height: 38,
      constraints: const BoxConstraints(maxWidth: 300),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: active ? AppColors.primarySoft : AppColors.card,
        border: Border.all(color: active ? AppColors.primary.withValues(alpha: 0.4) : AppColors.border),
        borderRadius: BorderRadius.circular(AppRadius.button),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 17, color: fg),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.caption.copyWith(color: fg, fontWeight: bold || active ? FontWeight.w700 : FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _ServiceRowCard extends StatelessWidget {
  final ServiceDetailRow row;
  final bool showTruck;
  final VoidCallback onTap;
  const _ServiceRowCard({required this.row, required this.showTruck, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final r = row;
    return AppCard(
      key: ValueKey('svc-card-${r.id}'),
      padding: const EdgeInsets.all(AppSpacing.md),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  [if (showTruck) r.truck, _dash(r.recordNo)].join(' · '),
                  style: AppText.body.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              DataTableStatusChip(label: serviceStatusLabel(r.status), color: serviceStatusColor(r.status)),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${_dayText(r.date)} · ${r.serviceType} · ${_kmText(r.km)} km',
            style: AppText.caption,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              Expanded(
                child: Text(
                  [
                    if (showTruck) truckOwnershipLabel(r.ownership),
                    _dash(r.garage),
                    '${r.itemsText} items',
                    if (r.d.optionalItems.isNotEmpty) '${r.d.optionalItems.length} optional',
                  ].join(' · '),
                  style: AppText.caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(formatServiceMoneyCents(r.totalCents), style: AppText.body.copyWith(fontWeight: FontWeight.w700)),
            ],
          ),
        ],
      ),
    );
  }
}

class _TruckMultiPicker extends StatefulWidget {
  final List<String> options;
  final Set<String> selected;
  final bool single;
  const _TruckMultiPicker({required this.options, required this.selected, this.single = false});
  @override
  State<_TruckMultiPicker> createState() => _TruckMultiPickerState();
}

class _TruckMultiPickerState extends State<_TruckMultiPicker> {
  late final Set<String> _sel = {...widget.selected};
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final q = vehicleMatchKey(_q);
    final shown = widget.options.where((t) => q.isEmpty || vehicleMatchKey(t).contains(q)).toList();
    return AlertDialog(
      key: const ValueKey('svc-truck-picker'),
      title: Text(widget.single ? 'Pick a truck' : 'Trucks'),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      // Short screens: the list shrinks so the dialog never overflows.
      scrollable: true,
      content: SizedBox(
        width: 360,
        height: (MediaQuery.sizeOf(context).height - 240).clamp(120.0, 420.0),
        child: Column(
          children: [
            TextField(
              key: const ValueKey('svc-truck-picker-search'),
              autofocus: false,
              decoration: const InputDecoration(hintText: 'Search truck', prefixIcon: Icon(Icons.search), isDense: true),
              onChanged: (v) => setState(() => _q = v),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: shown.isEmpty
                  ? const Center(child: Text('No matching trucks.'))
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (_, i) {
                        final t = shown[i];
                        if (widget.single) {
                          return ListTile(
                            key: ValueKey('svc-truck-option-$t'),
                            dense: true,
                            title: Text(t),
                            selected: _sel.contains(t),
                            onTap: () => Navigator.pop(context, {t}),
                          );
                        }
                        return CheckboxListTile(
                          key: ValueKey('svc-truck-option-$t'),
                          dense: true,
                          value: _sel.contains(t),
                          title: Text(t),
                          onChanged: (v) => setState(() => v == true ? _sel.add(t) : _sel.remove(t)),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        if (!widget.single)
          TextButton(
            key: const ValueKey('svc-truck-picker-all'),
            onPressed: () => Navigator.pop(context, <String>{}),
            child: const Text('ALL TRUCKS'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('CANCEL')),
        if (!widget.single)
          FilledButton(
            key: const ValueKey('svc-truck-picker-done'),
            onPressed: () => Navigator.pop(context, _sel),
            child: const Text('DONE'),
          ),
      ],
    );
  }
}

// ---------------- detail sheet ----------------

Future<void> showServiceDetailSheet(
  BuildContext context,
  ServiceDetailRow row, {
  required FirebaseFirestore db,
  required ServiceNameOf nameOf,
  FirebaseFirestore? firestoreOverride,
  String? currentUidOverride,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 760),
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.9,
      child: ServiceDetailSheet(
        row: row,
        db: db,
        nameOf: nameOf,
        firestoreOverride: firestoreOverride,
        currentUidOverride: currentUidOverride,
      ),
    ),
  );
}

class ServiceDetailSheet extends StatefulWidget {
  final ServiceDetailRow row;
  final FirebaseFirestore db;
  final ServiceNameOf nameOf;
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  const ServiceDetailSheet({
    super.key,
    required this.row,
    required this.db,
    required this.nameOf,
    this.firestoreOverride,
    this.currentUidOverride,
  });

  @override
  State<ServiceDetailSheet> createState() => _ServiceDetailSheetState();
}

class _ServiceDetailSheetState extends State<ServiceDetailSheet> {
  late Future<List<ServiceEvent>> _events = loadServiceEvents(widget.db, widget.row.id);

  // Every record field, in reading order.
  List<(String, String)> _fields() {
    final r = widget.row;
    final nameOf = widget.nameOf;
    return [
      ('Record', _dash(r.recordNo)),
      ('Truck', _dash(r.truck)),
      ('Company / Private', truckOwnershipLabel(r.ownership)),
      ('Service type', r.serviceType),
      ('Status', serviceStatusLabel(r.status)),
      ('Service date', _dayText(r.date)),
      ('Km at service', _kmText(r.km)),
      ('Milestone km', _kmText(r.d.milestoneKm)),
      ('Late by km', r.d.lateKm == null ? '-' : '${r.d.lateKm}'),
      ('Next due km', _kmText(r.nextDueKm)),
      ('Next due date', _dayText(r.nextDueDate)),
      ('Garage / technician', _dash(r.garage)),
      ('Garage contact', _dash(r.d.garageContact)),
      ('Submitted by', serviceSubmittedBy(r, nameOf)),
      ('Submitted at', _dateTimeText(r.d.submittedAt)),
      ('Approved / decided by', serviceDecidedBy(r, nameOf)),
      ('Decided at', _dateTimeText(r.d.decidedAt)),
      ('Approval / return note', _dash(r.approvalNote)),
      ('Optional items cost', formatServiceMoneyCents(r.d.optionalTotalCents)),
      ('Total cost', formatServiceMoneyCents(r.totalCents)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.row;
    return ListView(
      key: const ValueKey('svc-detail-sheet'),
      padding: const EdgeInsets.fromLTRB(AppSpacing.md, 0, AppSpacing.md, AppSpacing.xl),
      children: [
        Row(
          children: [
            Expanded(
              child: Text('${_dash(r.recordNo)} · ${r.truck}',
                  style: AppText.title, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
            DataTableStatusChip(label: serviceStatusLabel(r.status), color: serviceStatusColor(r.status)),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth >= 520 ? 2 : 1;
          final w = (c.maxWidth - (cols - 1) * AppSpacing.md) / cols;
          return Wrap(
            spacing: AppSpacing.md,
            runSpacing: 6,
            children: [
              for (final (k, v) in _fields())
                SizedBox(
                  width: w,
                  child: Row(
                    key: ValueKey('svc-detail-field-$k'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 150, child: Text(k, style: AppText.caption)),
                      Expanded(child: Text(v, style: AppText.body)),
                    ],
                  ),
                ),
            ],
          );
        }),
        const SizedBox(height: AppSpacing.lg),
        ServiceRecordDetailsSections(
          details: r.d,
          photosBuilder: (_) => serviceAttachmentsViewer(r.d.photos, r.d.voices),
        ),
        const SizedBox(height: AppSpacing.lg),
        const SectionHeader(title: 'Approval history'),
        const SizedBox(height: AppSpacing.sm),
        FutureBuilder<List<ServiceEvent>>(
          future: _events,
          builder: (context, snap) {
            if (snap.hasError) {
              return Row(
                key: const ValueKey('svc-detail-events-error'),
                children: [
                  Expanded(child: Text('Could not load history: ${snap.error}', style: AppText.caption)),
                  TextButton(
                    onPressed: () => setState(() => _events = loadServiceEvents(widget.db, r.id)),
                    child: const Text('RETRY'),
                  ),
                ],
              );
            }
            if (!snap.hasData) {
              return const Padding(
                padding: EdgeInsets.all(AppSpacing.sm),
                child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
              );
            }
            final events = snap.data!;
            if (events.isEmpty) return Text('No history recorded.', style: AppText.caption);
            return Column(
              key: const ValueKey('svc-detail-events'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < events.length; i++)
                  Padding(
                    key: ValueKey('svc-detail-event-$i'),
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Padding(
                          padding: EdgeInsets.only(top: 5, right: 8),
                          child: Icon(Icons.circle, size: 8, color: AppColors.primary),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${events[i].action} · ${_eventBy(events[i], widget.nameOf)}',
                                style: AppText.body.copyWith(fontWeight: FontWeight.w600),
                              ),
                              Text(
                                '${_dateTimeText(events[i].at)}${events[i].summary.isEmpty ? '' : ' · ${events[i].summary}'}',
                                style: AppText.caption,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: AppSpacing.md),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            key: const ValueKey('svc-detail-open-record'),
            onPressed: () => pushWebAware(
              context,
              ServiceApprovalDetailScreen(
                recordId: r.id,
                firestoreOverride: widget.firestoreOverride,
                currentUidOverride: widget.currentUidOverride,
              ),
            ),
            icon: const Icon(Icons.open_in_new),
            label: const Text('OPEN RECORD'),
          ),
        ),
      ],
    );
  }
}
