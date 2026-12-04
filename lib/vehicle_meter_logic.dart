// VEHICLE METER — the one km truth per truck (vehicle_km_cache/{id}).
//
// Pure Dart (no Flutter, no Firestore types) so the same rules run in the
// app AND in a server-side collector script later:
//   * meterKm only ever goes up automatically — a Traccar total that drops
//     (server restore, device swap, total reset) moves offsetKm instead,
//     so the meter continues from where it was. Never lowered, never 0.
//   * meterKm = traccarTotalKm + offsetKm while the device is steady.
//   * Only an admin / owner "Set meter" may lower it (with a reason).
// Doc fields: meterKm, km (mirror of meterKm for old readers),
// traccarTotalKm, offsetKm, source ('traccar' | 'collector' | 'manual'),
// gpsDeviceId, vehicleNumber, updatedAt, updatedBy.

const String kMeterSourceTraccar = 'traccar';
const String kMeterSourceCollector = 'collector';
const String kMeterSourceManual = 'manual';

// Write policy (shared with the collector).
const double kMeterMinIncreaseKm = 0.5;
const Duration kMeterHeartbeat = Duration(minutes: 10);
// In-app fallback writer only: one write per truck per client per 5 min.
const Duration kMeterClientMinInterval = Duration(minutes: 5);
// A Traccar total this little below the last one is GPS jitter, not a
// reset: ignored (meter and offset unchanged).
const double kMeterJitterKm = 1.0;
// Cluster "stale" chip: meter older than this and no live Traccar value.
const Duration kMeterStaleAfter = Duration(minutes: 15);
const int kMeterReasonMinLength = 3;

double? _num(Object? v) => v is num && v.isFinite ? v.toDouble() : null;

// Meter precision: 3 decimals = 1 metre. Applied to every stored value
// (meterKm / traccarTotalKm / offsetKm) so float noise from metres/1000 and
// offset sums never piles up; whole-km rounding happens only at display.
double roundMeterKm(double km) => (km * 1000).roundToDouble() / 1000;

class VehicleMeter {
  final String vehicleNumber;
  final double meterKm;
  final double? traccarTotalKm;
  // Null = not anchored to a Traccar total yet (old docs, or a manual set
  // made before any Traccar total was known).
  final double? offsetKm;
  final DateTime? updatedAt;
  final String source;
  final String? gpsDeviceId;
  const VehicleMeter({
    required this.vehicleNumber,
    required this.meterKm,
    this.traccarTotalKm,
    this.offsetKm,
    this.updatedAt,
    this.source = kMeterSourceTraccar,
    this.gpsDeviceId,
  });

  // Reads both shapes: new (meterKm) and old (km only). [updatedAt] is
  // passed in already converted (the caller owns Timestamp handling).
  static VehicleMeter? fromMap(Map<String, dynamic>? d, {DateTime? updatedAt, String vehicleNumber = ''}) {
    if (d == null) return null;
    final meter = _num(d['meterKm']) ?? _num(d['km']);
    if (meter == null || meter <= 0) return null;
    return VehicleMeter(
      vehicleNumber: (d['vehicleNumber'] ?? vehicleNumber).toString(),
      meterKm: meter,
      traccarTotalKm: _num(d['traccarTotalKm']),
      offsetKm: _num(d['offsetKm']),
      updatedAt: updatedAt,
      source: (d['source'] ?? kMeterSourceTraccar).toString(),
      gpsDeviceId: (d['gpsDeviceId'] as String?)?.trim(),
    );
  }

  // Waiting for the first Traccar total after a manual set.
  bool get unanchored => offsetKm == null && source == kMeterSourceManual;
}

class MeterUpdate {
  final double meterKm;
  final double traccarTotalKm;
  final double offsetKm;
  // True when offsetKm differs from the stored one (must be persisted, or
  // the next reading would recompute from the old offset).
  final bool offsetChanged;
  // Total dropped / device swapped / manual base: offset re-anchored.
  final bool reanchored;
  const MeterUpdate({
    required this.meterKm,
    required this.traccarTotalKm,
    required this.offsetKm,
    this.offsetChanged = false,
    this.reanchored = false,
  });
}

// The meter after a Traccar total [t] (km) arrives. Null = nothing to
// change (bad reading, or jitter). Never returns a meter below the cached
// one, never 0.
//  * First ever reading: meter = t + baseKm.
//  * Device swapped (different gpsDeviceId), or a manual base waiting for
//    its first total: offset = meter - t (the meter continues from here).
//  * t + offset >= meter: the meter moves up to t + offset.
//  * t dropped by > kMeterJitterKm: offset = meter - t, meter unchanged.
MeterUpdate? applyTraccarTotal(VehicleMeter? cache, double total, {String? gpsDeviceId, double baseKm = 0}) {
  if (!total.isFinite || total <= 0) return null;
  final t = roundMeterKm(total);
  if (t <= 0) return null;
  if (cache == null || cache.meterKm <= 0) {
    return MeterUpdate(
        meterKm: roundMeterKm(t + baseKm), traccarTotalKm: t, offsetKm: roundMeterKm(baseKm), offsetChanged: true);
  }
  final swapped = gpsDeviceId != null &&
      gpsDeviceId.isNotEmpty &&
      (cache.gpsDeviceId ?? '').isNotEmpty &&
      gpsDeviceId != cache.gpsDeviceId;
  if (swapped || cache.unanchored) {
    return MeterUpdate(
      meterKm: cache.meterKm,
      traccarTotalKm: t,
      offsetKm: roundMeterKm(cache.meterKm - t),
      offsetChanged: true,
      reanchored: true,
    );
  }
  final offset = cache.offsetKm ?? 0;
  final candidate = roundMeterKm(t + offset);
  if (candidate >= cache.meterKm) {
    return MeterUpdate(
      meterKm: candidate,
      traccarTotalKm: t,
      offsetKm: offset,
      // An old doc without offsetKm is offset 0 already: not a change.
    );
  }
  if (cache.meterKm - candidate < kMeterJitterKm) return null;
  return MeterUpdate(
    meterKm: cache.meterKm,
    traccarTotalKm: t,
    offsetKm: roundMeterKm(cache.meterKm - t),
    offsetChanged: true,
    reanchored: true,
  );
}

// Write when: no doc yet; the offset changed; the meter grew >= 0.5 km
// since the stored value; or the stored value is >= 10 min old
// (heartbeat). Never when it would lower the meter.
bool shouldWriteMeter({required MeterUpdate update, VehicleMeter? stored, required DateTime now}) {
  if (stored == null) return true;
  if (update.meterKm < stored.meterKm) return false;
  if (update.offsetChanged) return true;
  if (update.meterKm - stored.meterKm >= kMeterMinIncreaseKm - 1e-9) return true;
  final at = stored.updatedAt;
  return at == null || now.difference(at) >= kMeterHeartbeat;
}

// In-app writer only: at most one write per truck per client per 5 min.
bool clientMayWriteMeter(DateTime? lastClientWriteAt, DateTime now) =>
    lastClientWriteAt == null || now.difference(lastClientWriteAt) >= kMeterClientMinInterval;

// Fields for a Traccar-driven write (updatedAt / updatedBy added by the
// caller). km mirrors meterKm so every older reader keeps working.
Map<String, dynamic> meterTraccarFields({
  required String vehicleNumber,
  required MeterUpdate update,
  String? gpsDeviceId,
  String source = kMeterSourceTraccar,
}) =>
    {
      'vehicleNumber': vehicleNumber,
      'km': roundMeterKm(update.meterKm),
      'meterKm': roundMeterKm(update.meterKm),
      'traccarTotalKm': roundMeterKm(update.traccarTotalKm),
      'offsetKm': roundMeterKm(update.offsetKm),
      'source': source,
      'gpsDeviceId': ?gpsDeviceId,
    };

// Manual set / raise: the new meter, and an offset so the next Traccar
// total continues from it (null when no Traccar total is known yet — the
// first one then anchors, see applyTraccarTotal).
({double meterKm, double? offsetKm}) manualMeter(VehicleMeter? cache, double newMeterKm) => (
      meterKm: roundMeterKm(newMeterKm),
      offsetKm: cache?.traccarTotalKm == null ? null : roundMeterKm(newMeterKm - cache!.traccarTotalKm!),
    );

// "Set meter" (admin / owner; may lower). Null = valid.
String? validateSetMeter({required double? newMeterKm, required String reason}) {
  if (newMeterKm == null || !newMeterKm.isFinite) return 'Enter the odometer km.';
  if (newMeterKm <= 0) return 'The meter must be more than 0 km.';
  if (newMeterKm > 9999999) return 'The meter can have at most 7 digits.';
  if (reason.trim().length < kMeterReasonMinLength) {
    return 'Reason required (at least $kMeterReasonMinLength characters).';
  }
  return null;
}

// "Raise meter" from a service form's done km: only upward.
bool canRaiseMeter(double? currentMeterKm, double newKm) =>
    newKm.isFinite && newKm > 0 && (currentMeterKm == null || newKm > currentMeterKm + 1e-9);

// ---- digital cluster ----

// max(Firestore meter, live Traccar total + offset). Live is ignored when
// it can't be trusted against this meter: no offset known after a manual
// set, or the live device is not the one the offset belongs to.
double? clusterDisplayKm({VehicleMeter? meter, double? liveTotalKm, String? liveGpsDeviceId}) {
  final m = meter?.meterKm;
  if (liveTotalKm == null || liveTotalKm <= 0) return m;
  if (meter == null) return liveTotalKm;
  if (meter.unanchored) return m;
  if ((liveGpsDeviceId ?? '').isNotEmpty &&
      (meter.gpsDeviceId ?? '').isNotEmpty &&
      liveGpsDeviceId != meter.gpsDeviceId) {
    return m;
  }
  final live = liveTotalKm + (meter.offsetKm ?? 0);
  return live > meter.meterKm ? live : meter.meterKm;
}

// "0015400" — 7 odometer digits (whole km, capped at 9999999).
String odometerDigits(double? km) {
  if (km == null || !km.isFinite || km < 0) return '-------';
  final v = odometerTenthsKm(km).floor().clamp(0, 9999999);
  return v.toString().padLeft(7, '0');
}

enum ClusterMotion { moving, idle, stopped, offline }

const double kClusterMovingKmh = 3;
const Duration kClusterFixStaleAfter = Duration(minutes: 5);

ClusterMotion clusterMotion({
  required bool reachable,
  int? kmh,
  DateTime? fixTime,
  bool? ignition,
  bool? motion,
  required DateTime now,
}) {
  if (!reachable || fixTime == null || now.difference(fixTime) > kClusterFixStaleAfter) {
    return ClusterMotion.offline;
  }
  if ((kmh ?? 0) >= kClusterMovingKmh || (motion == true && (kmh ?? 0) > 0)) return ClusterMotion.moving;
  if (ignition == true) return ClusterMotion.idle;
  return ClusterMotion.stopped;
}

String clusterMotionLabel(ClusterMotion m) => switch (m) {
      ClusterMotion.moving => 'Moving',
      ClusterMotion.idle => 'Idle',
      ClusterMotion.stopped => 'Stopped',
      ClusterMotion.offline => 'Offline',
    };

bool meterIsStale({VehicleMeter? meter, required bool hasLive, required DateTime now}) =>
    !hasLive && (meter?.updatedAt == null || now.difference(meter!.updatedAt!) > kMeterStaleAfter);

// A live Traccar total expressed on the meter (what the meter WOULD be
// after this reading) — for screens that read a live total but don't
// write. Never below the stored meter.
double meterKmForLiveTotal(VehicleMeter? meter, double totalKm, {String? gpsDeviceId}) =>
    applyTraccarTotal(meter, totalKm, gpsDeviceId: gpsDeviceId)?.meterKm ?? meter?.meterKm ?? totalKm;

// ---- odometer tenths + live interpolation (display only, never written) ----

// floor(km * 10) / 10 — the odometer's 100 m wheel. Rounded to metres
// first so 2.3 (= 2.2999999…) still reads 2.3, never 2.2.
double odometerTenthsKm(double km) => (roundMeterKm(km) * 10 + 1e-6).floorToDouble() / 10;

// The tenth digit (0-9) of [km].
int odometerTenthDigit(double km) => ((odometerTenthsKm(km) * 10).round()) % 10;

// Does this value carry real sub-km precision? Docs written before the
// meter hold whole km — their tenth wheel shows a static 0, never an
// invented decimal.
bool meterHasDecimals(VehicleMeter? m) {
  bool frac(double? v) => v != null && (roundMeterKm(v) - roundMeterKm(v).truncateToDouble()).abs() > 1e-9;
  return frac(m?.meterKm) || frac(m?.traccarTotalKm) || frac(m?.offsetKm);
}

// Interpolation never runs further ahead of the last real reading than
// this much driving at the last speed.
const Duration kOdoInterpolationCap = Duration(seconds: 20);
// How often the cluster advances the display while Moving.
const Duration kOdoTick = Duration(milliseconds: 1000);

// base + speed x elapsed, elapsed capped at kOdoInterpolationCap.
double interpolateKm({required double baseKm, required DateTime baseAt, required double speedKmh, required DateTime now}) {
  if (speedKmh <= 0) return baseKm;
  var ms = now.difference(baseAt).inMilliseconds;
  if (ms < 0) ms = 0;
  if (ms > kOdoInterpolationCap.inMilliseconds) ms = kOdoInterpolationCap.inMilliseconds;
  return baseKm + speedKmh * ms / 3600000;
}

// What the odometer shows. [shownKm] only moves forward on its own; a real
// value that is LOWER than the shown one is either interpolation overshoot
// (hold until the real value catches up) or a real correction such as an
// admin "Set meter" (more than interpolation could ever have added: set
// instantly).
class OdoState {
  final double shownKm;
  final double baseKm; // last real value
  final DateTime baseAt;
  final double speedKmh; // 0 = no interpolation (Idle / Stopped / Offline)
  const OdoState({required this.shownKm, required this.baseKm, required this.baseAt, this.speedKmh = 0});

  bool get interpolating => speedKmh > 0;
}

// A real value arrived (Firestore meter or a live Traccar total).
OdoState odoOnReal(OdoState? prev, {required double realKm, required DateTime now, double speedKmh = 0}) {
  final v = speedKmh > 0 ? speedKmh : 0.0;
  if (prev == null) return OdoState(shownKm: realKm, baseKm: realKm, baseAt: now, speedKmh: v);
  var shown = realKm;
  if (realKm < prev.shownKm) {
    // Most the previous interpolation could have run ahead (+ 50 m slack).
    final maxAhead = prev.speedKmh * kOdoInterpolationCap.inMilliseconds / 3600000 + 0.05;
    if (prev.shownKm - realKm <= maxAhead) shown = prev.shownKm; // hold
  }
  return OdoState(shownKm: shown, baseKm: realKm, baseAt: now, speedKmh: v);
}

// A tick while Moving: advance toward base + speed x elapsed (capped),
// never backwards.
OdoState odoOnTick(OdoState s, DateTime now) {
  if (!s.interpolating) return s;
  final next = interpolateKm(baseKm: s.baseKm, baseAt: s.baseAt, speedKmh: s.speedKmh, now: now);
  if (next <= s.shownKm) return s;
  return OdoState(shownKm: next, baseKm: s.baseKm, baseAt: s.baseAt, speedKmh: s.speedKmh);
}

// Traccar knots -> km/h without rounding (interpolation needs the fraction).
double? knotsToKmhPrecise(Object? knots) => knots is num && knots.isFinite ? knots.toDouble() * 1.852 : null;
