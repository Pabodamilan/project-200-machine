// Fuel Vouchers — pure logic (no Flutter / Firebase imports): permissions,
// models, money rounding, voucher balance, full-to-full consumption,
// per-voucher km, per-truck stats and Asia/Colombo date ranges. Every
// number here is DERIVED from fills; nothing is stored as a running total.

// ---- Permissions ----
// users/{uid}.fuelPermissions: List<String>, ticked per user by an admin /
// owner (Manage Users -> access screen, "Fuel" group). NO role defaults:
// admin / owner always have all three; every other role (management,
// supervisor, driver, field_worker, technical, unloading_site, ...) has
// exactly what is ticked for that user — nothing when the field is absent.
// FUEL_ENTER / FUEL_MANAGE always imply FUEL_VIEW. Voiding vouchers and
// fills is admin / owner only (canVoidFuel), not a tickable permission.
const String kPermFuelView = 'FUEL_VIEW';
const String kPermFuelEnter = 'FUEL_ENTER';
const String kPermFuelManage = 'FUEL_MANAGE';
const List<String> kAllFuelPerms = [kPermFuelView, kPermFuelEnter, kPermFuelManage];

const Map<String, String> kFuelPermLabels = {
  kPermFuelView: 'View fuel',
  kPermFuelEnter: 'Record fuel fills',
  kPermFuelManage: 'Add / manage vouchers',
};

bool isFuelAdminRole(String? role) => role == 'admin' || role == 'owner';

// Adds VIEW when ENTER or MANAGE is present; drops unknown keys.
Set<String> normalizeFuelPerms(Iterable<String> perms) {
  final out = {...perms}.intersection({...kAllFuelPerms});
  if (out.contains(kPermFuelEnter) || out.contains(kPermFuelManage)) out.add(kPermFuelView);
  return out;
}

// Checkbox rule: ticking ENTER / MANAGE ticks VIEW; unticking VIEW
// unticks everything.
Set<String> toggleFuelPerm(Set<String> current, String key, bool on) {
  final next = {...current};
  if (on) {
    next.add(key);
  } else if (key == kPermFuelView) {
    next.clear();
  } else {
    next.remove(key);
  }
  return normalizeFuelPerms(next);
}

// VIEW is locked on while ENTER or MANAGE is ticked.
bool fuelViewLocked(Set<String> perms) =>
    perms.contains(kPermFuelEnter) || perms.contains(kPermFuelManage);

Set<String> effectiveFuelPerms(Map<String, dynamic>? user) {
  if (isFuelAdminRole(user?['role'] as String?)) return {...kAllFuelPerms};
  final list = user?['fuelPermissions'];
  if (list is! List) return <String>{};
  return normalizeFuelPerms(list.map((e) => e.toString()));
}

bool hasFuelPerm(Map<String, dynamic>? user, String key) => effectiveFuelPerms(user).contains(key);

bool canVoidFuel(Map<String, dynamic>? user) => isFuelAdminRole(user?['role'] as String?);

// "View fuel, Record fuel fills" / "none" — for audit summaries.
String describeFuelPerms(Set<String> perms) {
  final labels = [for (final k in kAllFuelPerms) if (perms.contains(k)) kFuelPermLabels[k]!];
  return labels.isEmpty ? 'none' : labels.join(', ');
}

// ---- Money ----
double roundMoney(double v) => (v * 100).roundToDouble() / 100;
const double kMoneyEpsilon = 0.005;

String formatRs(double v) {
  final neg = v < 0;
  final fixed = roundMoney(v.abs()).toStringAsFixed(2);
  final parts = fixed.split('.');
  final digits = parts[0];
  final b = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i != 0 && (digits.length - i) % 3 == 0) b.write(',');
    b.write(digits[i]);
  }
  return '${neg ? '-' : ''}Rs $b.${parts[1]}';
}

// amount / litres, 2 decimals. Null when litres <= 0.
double? pricePerLitre(double amount, double litres) =>
    litres <= 0 ? null : roundMoney(amount / litres);

// Voucher number uniqueness key (also the voucher doc id suffix).
String voucherNoKey(String voucherNo) =>
    voucherNo.trim().toUpperCase().replaceAll(RegExp(r'\s+'), ' ');
String voucherDocId(String voucherNo) =>
    'V_${voucherNoKey(voucherNo).replaceAll(RegExp(r'[^A-Z0-9]+'), '_')}';

// ---- Models ----
DateTime? _date(Object? v) {
  if (v == null) return null;
  if (v is DateTime) return v;
  try {
    // Firestore Timestamp without importing cloud_firestore.
    final d = (v as dynamic).toDate();
    if (d is DateTime) return d;
  } catch (_) {}
  return null;
}

double _num(Object? v) => (v as num?)?.toDouble() ?? 0;

class FuelVoucher {
  final String id;
  final String voucherNo;
  final String station;
  final double totalAmount;
  final DateTime? issuedDate;
  final DateTime? expiryDate;
  final String status; // active | closed | void
  final String note;
  final String createdByName;
  // Who created it (uid): the name shown is the CURRENT users/{uid} name.
  final String createdByUid;
  const FuelVoucher({
    required this.id,
    required this.voucherNo,
    required this.station,
    required this.totalAmount,
    this.issuedDate,
    this.expiryDate,
    this.status = 'active',
    this.note = '',
    this.createdByName = '',
    this.createdByUid = '',
  });

  factory FuelVoucher.fromMap(String id, Map<String, dynamic> d) => FuelVoucher(
        id: id,
        voucherNo: (d['voucherNo'] ?? '').toString(),
        station: (d['station'] ?? '').toString(),
        totalAmount: _num(d['totalAmount']),
        issuedDate: _date(d['issuedDate']),
        expiryDate: _date(d['expiryDate']),
        status: (d['status'] ?? 'active').toString(),
        note: (d['note'] ?? '').toString(),
        createdByName: (d['createdByName'] ?? '').toString(),
        createdByUid: (d['createdByUid'] ?? '').toString(),
      );

  bool get isActive => status == 'active';
  bool isExpired(DateTime now) => expiryDate != null && now.isAfter(expiryDate!);
}

class FuelFill {
  final String id;
  final String voucherId;
  final String voucherNo;
  final String vehicleId;
  final String vehicleNumber;
  final double litres;
  final double amount;
  final double? pricePerLitre;
  final bool fullTank;
  final double? kmAtFill;
  final String kmSource; // gps | manual
  final bool kmStale;
  final DateTime filledAt;
  final String status; // ok | void
  final String enteredByName;
  final String enteredByUid;
  final String note;
  final String voidReason;
  const FuelFill({
    required this.id,
    required this.voucherId,
    this.voucherNo = '',
    required this.vehicleId,
    this.vehicleNumber = '',
    required this.litres,
    required this.amount,
    this.pricePerLitre,
    this.fullTank = true,
    this.kmAtFill,
    this.kmSource = 'gps',
    this.kmStale = false,
    required this.filledAt,
    this.status = 'ok',
    this.enteredByName = '',
    this.enteredByUid = '',
    this.note = '',
    this.voidReason = '',
  });

  factory FuelFill.fromMap(String id, Map<String, dynamic> d) => FuelFill(
        id: id,
        voucherId: (d['voucherId'] ?? '').toString(),
        voucherNo: (d['voucherNo'] ?? '').toString(),
        vehicleId: (d['vehicleId'] ?? '').toString(),
        vehicleNumber: (d['vehicleNumber'] ?? '').toString(),
        litres: _num(d['litres']),
        amount: _num(d['amount']),
        pricePerLitre: (d['pricePerLitre'] as num?)?.toDouble(),
        fullTank: d['fullTank'] != false,
        kmAtFill: (d['kmAtFill'] as num?)?.toDouble(),
        kmSource: (d['kmSource'] ?? 'gps').toString(),
        kmStale: d['kmStale'] == true,
        filledAt: _date(d['filledAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
        status: (d['status'] ?? 'ok').toString(),
        enteredByName: (d['enteredByName'] ?? '').toString(),
        enteredByUid: (d['enteredByUid'] ?? '').toString(),
        note: (d['note'] ?? '').toString(),
        voidReason: (d['voidReason'] ?? '').toString(),
      );

  bool get isVoid => status == 'void';
  bool get kmQuestionable => kmStale || kmSource == 'manual' || kmAtFill == null;
}

List<FuelFill> activeFills(Iterable<FuelFill> fills) => fills.where((f) => !f.isVoid).toList();

// ---- Voucher balance (derived) ----
class VoucherSummary {
  final double total;
  final double used;
  final double litres;
  final int fills;
  final int trucks;
  const VoucherSummary({
    required this.total,
    required this.used,
    required this.litres,
    required this.fills,
    required this.trucks,
  });
  double get balance => roundMoney(total - used);
  double get usedRatio => total <= 0 ? 0 : (used / total).clamp(0, 1).toDouble();
  bool get exhausted => balance <= kMoneyEpsilon;
  bool get low => !exhausted && total > 0 && balance < total * 0.10;
}

VoucherSummary summarizeVoucher(FuelVoucher v, Iterable<FuelFill> fills) {
  final mine = activeFills(fills.where((f) => f.voucherId == v.id));
  return VoucherSummary(
    total: v.totalAmount,
    used: roundMoney(mine.fold(0.0, (a, f) => a + f.amount)),
    litres: mine.fold(0.0, (a, f) => a + f.litres),
    fills: mine.length,
    trucks: mine.map((f) => f.vehicleId).toSet().length,
  );
}

// Null = OK; otherwise the message to show.
String? validateFill({
  required double? litres,
  required double? amount,
  required double voucherBalance,
  bool voucherActive = true,
}) {
  if (!voucherActive) return 'This voucher is not active.';
  if (litres == null || litres <= 0) return 'Enter litres (more than 0).';
  if (amount == null || amount <= 0) return 'Enter the amount in Rs (more than 0).';
  if (roundMoney(amount) > roundMoney(voucherBalance) + kMoneyEpsilon) {
    return 'Amount is more than the voucher balance (${formatRs(voucherBalance)} left).';
  }
  return null;
}

const int kFuelFillNoteMax = 200;

// ---- Leftover balance notes (fuel_voucher_notes, append-only) ----
const List<String> kBalanceNoteCategories = [
  'Cash returned',
  'Carried to next voucher',
  'Station credit',
  'Other',
];

class FuelVoucherNote {
  final String id;
  final String voucherId;
  final String text;
  final double? amount;
  final String? category;
  final double balanceAtNote;
  final String createdByName;
  final String createdByUid;
  final DateTime? createdAt;
  const FuelVoucherNote({
    required this.id,
    required this.voucherId,
    required this.text,
    this.amount,
    this.category,
    this.balanceAtNote = 0,
    this.createdByName = '',
    this.createdByUid = '',
    this.createdAt,
  });

  factory FuelVoucherNote.fromMap(String id, Map<String, dynamic> d) => FuelVoucherNote(
        id: id,
        voucherId: (d['voucherId'] ?? '').toString(),
        text: (d['text'] ?? '').toString(),
        amount: (d['amount'] as num?)?.toDouble(),
        category: d['category'] as String?,
        balanceAtNote: _num(d['balanceAtNote']),
        createdByName: (d['createdByName'] ?? '').toString(),
        createdByUid: (d['createdByUid'] ?? '').toString(),
        createdAt: _date(d['createdAt']),
      );
}

// Null = OK; otherwise the message to show.
String? validateBalanceNote({required String text, double? amount, required double balance}) {
  if (text.trim().length < 3) return 'Write at least 3 characters about the remaining money.';
  if (amount != null) {
    if (amount <= 0) return 'Amount must be more than 0 (or leave it empty).';
    if (roundMoney(amount) > roundMoney(balance) + kMoneyEpsilon) {
      return 'Amount is more than the remaining balance (${formatRs(balance)}).';
    }
  }
  return null;
}

// A closed voucher with money left and no note yet.
bool balanceNoteMissing(FuelVoucher v, VoucherSummary s, int noteCount) =>
    v.status == 'closed' && s.balance > kMoneyEpsilon && noteCount == 0;

// ---- Consumption (full tank -> full tank, per truck, across vouchers) ----
const double kMinKmPerL = 0.5;
const double kMaxKmPerL = 30;

class FuelInterval {
  final FuelFill from; // previous FULL fill
  final FuelFill to; // this FULL fill
  final List<FuelFill> partials; // non-full fills strictly between
  final double litres; // to + partials
  final double amount;
  final double? km;
  final List<String> checkReasons;
  const FuelInterval({
    required this.from,
    required this.to,
    required this.partials,
    required this.litres,
    required this.amount,
    required this.km,
    required this.checkReasons,
  });
  double? get kmPerL => km == null || km! <= 0 || litres <= 0 ? null : km! / litres;
  double? get lPer100km => km == null || km! <= 0 ? null : litres / km! * 100;
  double? get rsPerKm => km == null || km! <= 0 ? null : amount / km!;
  bool get needsCheck => checkReasons.isNotEmpty;
}

List<FuelFill> _sorted(Iterable<FuelFill> fills) =>
    activeFills(fills)..sort((a, b) => a.filledAt.compareTo(b.filledAt));

List<FuelInterval> fuelIntervals(Iterable<FuelFill> truckFills) {
  final fills = _sorted(truckFills);
  final out = <FuelInterval>[];
  FuelFill? lastFull;
  var between = <FuelFill>[];
  for (final f in fills) {
    if (!f.fullTank) {
      if (lastFull != null) between.add(f);
      continue;
    }
    if (lastFull != null) {
      final involved = [lastFull, ...between, f];
      final litres = f.litres + between.fold(0.0, (a, p) => a + p.litres);
      final amount = roundMoney(f.amount + between.fold(0.0, (a, p) => a + p.amount));
      final km = (f.kmAtFill != null && lastFull.kmAtFill != null) ? f.kmAtFill! - lastFull.kmAtFill! : null;
      final reasons = <String>[];
      if (km == null) {
        reasons.add('km missing');
      } else if (km <= 0) {
        reasons.add('km not increasing');
      } else {
        final kpl = km / litres;
        if (kpl < kMinKmPerL || kpl > kMaxKmPerL) reasons.add('km/L out of range');
      }
      if (involved.any((x) => x.kmStale)) reasons.add('GPS km stale');
      if (involved.any((x) => x.kmSource == 'manual')) reasons.add('manual km');
      out.add(FuelInterval(
        from: lastFull,
        to: f,
        partials: List.unmodifiable(between),
        litres: litres,
        amount: amount,
        km: km,
        checkReasons: reasons,
      ));
    }
    lastFull = f;
    between = <FuelFill>[];
  }
  return out;
}

// km/L of the full-to-full interval that ENDS at each fill (fill id ->
// interval), across all of the truck's fills (vouchers don't reset km).
Map<String, FuelInterval> intervalsByEndFill(Iterable<FuelFill> fills) {
  final byTruck = <String, List<FuelFill>>{};
  for (final f in fills) {
    byTruck.putIfAbsent(f.vehicleId, () => []).add(f);
  }
  return {
    for (final list in byTruck.values)
      for (final i in fuelIntervals(list)) i.to.id: i,
  };
}

// "first fill" for the truck's earliest (non-void) fill — no baseline.
String? fillBaselineNote(FuelFill fill, Iterable<FuelFill> truckFills) {
  final s = _sorted(truckFills);
  return s.isNotEmpty && s.first.id == fill.id ? 'first fill' : null;
}

// Sum-km / sum-litres over intervals (ignores intervals without km > 0).
double? averageKmPerL(Iterable<FuelInterval> intervals) {
  var km = 0.0, l = 0.0;
  for (final i in intervals) {
    if (i.km == null || i.km! <= 0) continue;
    km += i.km!;
    l += i.litres;
  }
  return l <= 0 || km <= 0 ? null : km / l;
}

// ---- Per voucher, per truck ----
class VoucherTruckRow {
  final String vehicleId;
  final String vehicleNumber;
  final int fills;
  final double litres;
  final double amount;
  // From the last fill BEFORE this voucher (else the first fill on it) to
  // the truck's last fill on it — km is never reset by voucher.
  final double? kmDriven;
  final bool hasBaselineBeforeVoucher;
  // Full-to-full intervals that END on this voucher (sum km / sum L).
  final double? kmPerL;
  final bool needsCheck;
  const VoucherTruckRow({
    required this.vehicleId,
    required this.vehicleNumber,
    required this.fills,
    required this.litres,
    required this.amount,
    required this.kmDriven,
    required this.hasBaselineBeforeVoucher,
    required this.kmPerL,
    required this.needsCheck,
  });
}

// [allTruckFills]: every known fill of the trucks involved (any voucher),
// so the baseline before this voucher can be found.
List<VoucherTruckRow> voucherTruckBreakdown(String voucherId, Iterable<FuelFill> allTruckFills) {
  final byTruck = <String, List<FuelFill>>{};
  for (final f in activeFills(allTruckFills)) {
    byTruck.putIfAbsent(f.vehicleId, () => []).add(f);
  }
  final rows = <VoucherTruckRow>[];
  byTruck.forEach((truck, list) {
    final sorted = _sorted(list);
    final onV = sorted.where((f) => f.voucherId == voucherId).toList();
    if (onV.isEmpty) return;
    final firstIdx = sorted.indexOf(onV.first);
    final baseline = firstIdx > 0 ? sorted[firstIdx - 1] : onV.first;
    final last = onV.last;
    final kmDriven = (last.kmAtFill != null && baseline.kmAtFill != null)
        ? last.kmAtFill! - baseline.kmAtFill!
        : null;
    final ending = fuelIntervals(sorted).where((i) => i.to.voucherId == voucherId).toList();
    rows.add(VoucherTruckRow(
      vehicleId: truck,
      vehicleNumber: onV.first.vehicleNumber,
      fills: onV.length,
      litres: onV.fold(0.0, (a, f) => a + f.litres),
      amount: roundMoney(onV.fold(0.0, (a, f) => a + f.amount)),
      kmDriven: kmDriven,
      hasBaselineBeforeVoucher: firstIdx > 0,
      kmPerL: averageKmPerL(ending),
      needsCheck: ending.any((i) => i.needsCheck) || onV.any((f) => f.kmQuestionable),
    ));
  });
  rows.sort((a, b) => a.vehicleNumber.compareTo(b.vehicleNumber));
  return rows;
}

// ---- Per truck (Trucks tab) ----
enum FuelTrend { up, down, flat, none }

class TruckFuelStats {
  final String vehicleId;
  final String vehicleNumber;
  final FuelFill? lastFill;
  final double litresInRange;
  final double amountInRange;
  final double? avgKmPerLLast3;
  final double? avgKmPerLOverall;
  final FuelTrend trend;
  final int checkCount;
  final List<FuelInterval> intervals;
  const TruckFuelStats({
    required this.vehicleId,
    required this.vehicleNumber,
    required this.lastFill,
    required this.litresInRange,
    required this.amountInRange,
    required this.avgKmPerLLast3,
    required this.avgKmPerLOverall,
    required this.trend,
    required this.checkCount,
    required this.intervals,
  });
}

// Range: [start, end) instants. Trend = latest interval km/L vs the
// average of the up to 3 before it (±5 % = flat).
List<TruckFuelStats> truckFuelStats(Iterable<FuelFill> fills, {required DateTime start, required DateTime end}) {
  final byTruck = <String, List<FuelFill>>{};
  for (final f in activeFills(fills)) {
    byTruck.putIfAbsent(f.vehicleId, () => []).add(f);
  }
  final out = <TruckFuelStats>[];
  byTruck.forEach((truck, list) {
    final sorted = _sorted(list);
    final inRange = sorted.where((f) => !f.filledAt.isBefore(start) && f.filledAt.isBefore(end));
    final intervals = fuelIntervals(sorted);
    final good = intervals.where((i) => i.kmPerL != null).toList();
    final last3 = good.length <= 3 ? good : good.sublist(good.length - 3);
    var trend = FuelTrend.none;
    if (good.length >= 2) {
      final latest = good.last.kmPerL!;
      final prev = averageKmPerL(good.sublist((good.length - 4).clamp(0, good.length - 1), good.length - 1));
      if (prev != null) {
        final diff = (latest - prev) / prev;
        trend = diff > 0.05 ? FuelTrend.up : diff < -0.05 ? FuelTrend.down : FuelTrend.flat;
      }
    }
    out.add(TruckFuelStats(
      vehicleId: truck,
      vehicleNumber: sorted.last.vehicleNumber,
      lastFill: sorted.last,
      litresInRange: inRange.fold(0.0, (a, f) => a + f.litres),
      amountInRange: roundMoney(inRange.fold(0.0, (a, f) => a + f.amount)),
      avgKmPerLLast3: averageKmPerL(last3),
      avgKmPerLOverall: averageKmPerL(good),
      trend: trend,
      checkCount: intervals.where((i) => i.needsCheck).length,
      intervals: intervals,
    ));
  });
  out.sort((a, b) => a.vehicleNumber.compareTo(b.vehicleNumber));
  return out;
}

// ---- GPS km at fill ----
class GpsKmReading {
  final double km;
  final DateTime? fixTime;
  const GpsKmReading(this.km, this.fixTime);
}

const Duration kFuelKmStaleAfter = Duration(minutes: 15);

// Stale = no fix time, fix older than 15 min, or the km has not moved past
// the truck's previous fill (Traccar totalDistance frozen after a restore).
bool isGpsKmStale(GpsKmReading r, {required DateTime now, double? previousFillKm}) {
  if (r.fixTime == null || now.difference(r.fixTime!) > kFuelKmStaleAfter) return true;
  if (previousFillKm != null && r.km <= previousFillKm) return true;
  return false;
}

// ---- Asia/Colombo days (UTC+05:30, no DST) ----
const Duration kColomboOffset = Duration(hours: 5, minutes: 30);

DateTime colomboDayStart(int y, int m, int d) => DateTime.utc(y, m, d).subtract(kColomboOffset);

// [start, end) instants for a Colombo calendar month; offset 0 = this
// month, -1 = last month.
({DateTime start, DateTime end}) colomboMonthRange(DateTime now, {int offset = 0}) {
  final wall = now.toUtc().add(kColomboOffset);
  final first = DateTime.utc(wall.year, wall.month + offset, 1);
  final next = DateTime.utc(first.year, first.month + 1, 1);
  return (
    start: colomboDayStart(first.year, first.month, 1),
    end: colomboDayStart(next.year, next.month, 1),
  );
}

// Inclusive Colombo days [from, to] -> [start, end) instants.
({DateTime start, DateTime end}) colomboDaysRange(DateTime fromDay, DateTime toDay) => (
      start: colomboDayStart(fromDay.year, fromDay.month, fromDay.day),
      end: colomboDayStart(toDay.year, toDay.month, toDay.day + 1),
    );

String colomboYmdHm(DateTime instant) {
  final w = instant.toUtc().add(kColomboOffset);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${w.year}-${two(w.month)}-${two(w.day)} ${two(w.hour)}:${two(w.minute)}';
}

String colomboYmd(DateTime instant) => colomboYmdHm(instant).substring(0, 10);

String formatKm(double? km) => km == null ? '-' : '${km.round()} km';
String formatKmPerL(double? v) => v == null ? '-' : v.toStringAsFixed(2);

// ---- Truck km from Firestore (vehicle_km_cache) — no Traccar in fuel ----
// A reading is stale when it is older than 15 minutes (or has no time).
const Duration kFuelKmCacheStaleAfter = Duration(minutes: 15);

class TruckKmReading {
  final double km;
  final DateTime? updatedAt;
  // Only when the cache doc already stores them (never added by fuel code).
  final double? lastLat;
  final double? lastLng;
  final double? speedKmh;
  const TruckKmReading(this.km, this.updatedAt, {this.lastLat, this.lastLng, this.speedKmh});
  bool isStale(DateTime now) => updatedAt == null || now.difference(updatedAt!) > kFuelKmCacheStaleAfter;
}

// vehicle_km_cache/{id} data -> reading; null when there is no usable km.
// The Vehicle Meter (meterKm); docs written before the meter: km.
TruckKmReading? truckKmFromCacheDoc(Map<String, dynamic>? d) {
  final km = (d?['meterKm'] as num?)?.toDouble() ?? (d?['km'] as num?)?.toDouble();
  if (d == null || km == null || km <= 0) return null;
  return TruckKmReading(
    km,
    _date(d['updatedAt']),
    lastLat: (d['lastLat'] as num?)?.toDouble(),
    lastLng: (d['lastLng'] as num?)?.toDouble(),
    speedKmh: (d['speed'] as num?)?.toDouble(),
  );
}

// "updated just now" / "updated 3 min ago" / "updated 2 h ago" / ...
String kmUpdatedAgoText(DateTime? at, DateTime now) {
  if (at == null) return 'update time unknown';
  final a = now.difference(at);
  if (a.inSeconds < 60) return 'updated just now';
  if (a.inMinutes < 60) return 'updated ${a.inMinutes} min ago';
  if (a.inHours < 48) return 'updated ${a.inHours} h ago';
  return 'updated ${a.inDays} days ago';
}

// ---- km cache writer throttle (pure) ----
// Write only when: this client has not written this truck in the last 5
// minutes, the km is positive and NOT lower than the cached km (never
// decreases), and either it grew by >= 1.0 km or the cached value is older
// than 10 minutes (refresh its time).
const Duration kKmCacheClientMinInterval = Duration(minutes: 5);
const Duration kKmCacheRefreshAfter = Duration(minutes: 10);
const double kKmCacheMinIncrease = 1.0;

bool shouldWriteKmCache({
  required double newKm,
  double? cachedKm,
  DateTime? cachedAt,
  DateTime? lastClientWriteAt,
  required DateTime now,
}) {
  if (newKm <= 0) return false;
  if (lastClientWriteAt != null && now.difference(lastClientWriteAt) < kKmCacheClientMinInterval) return false;
  if (cachedKm == null) return true;
  if (newKm < cachedKm) return false;
  if (newKm - cachedKm >= kKmCacheMinIncrease) return true;
  return cachedAt == null || now.difference(cachedAt) >= kKmCacheRefreshAfter;
}
