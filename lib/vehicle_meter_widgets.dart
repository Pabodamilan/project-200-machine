// VEHICLE METER UI — digital cluster (odometer + live speed), the truck's
// "Next services" list, admin / owner "Set meter" and the service form's
// "Raise meter". Rules live in vehicle_meter_logic.dart.
//
// Reads: one single-doc listener on vehicle_km_cache/{id} per open screen.
// Live speed / live total: Traccar /api/positions every 15 s, only while
// the screen is open, visible and the app is in the foreground — never
// written to Firestore (the display only).
import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_theme.dart';
import 'fuel_logic.dart' show kmUpdatedAgoText;
import 'fuel_screens.dart' show fuelDur, kFuelCurve;
import 'main.dart'
    show
        kVehicleKmCacheCollection,
        normalizeVehicleKmCacheId,
        hasRepairPerm,
        kPermServiceDo,
        knotsToKmh,
        totalDistanceKmFromPositions,
        fetchServiceItemsDueForVehicle,
        ServiceItemDue,
        ServiceItemDueStatus,
        ServiceProvisionalState,
        GarageService;
import 'vehicle_meter_logic.dart';

const String kVehicleMeterEvents = 'events';
const Duration kClusterRefresh = Duration(seconds: 15);

DocumentReference<Map<String, dynamic>> vehicleMeterRef(
  FirebaseFirestore db,
  String vehicleNumber,
) => db
    .collection(kVehicleKmCacheCollection)
    .doc(normalizeVehicleKmCacheId(vehicleNumber));

VehicleMeter? vehicleMeterFromSnap(
  DocumentSnapshot<Map<String, dynamic>> snap,
  String vehicleNumber,
) {
  final ts = snap.data()?['updatedAt'];
  return VehicleMeter.fromMap(
    snap.data(),
    updatedAt: ts is Timestamp ? ts.toDate() : null,
    vehicleNumber: vehicleNumber,
  );
}

bool canSetVehicleMeter(Map<String, dynamic>? userData) {
  final role = userData?['role'];
  return role == 'admin' || role == 'owner';
}

// Raise from a service form: admin / owner, or SERVICE_DO (the people who
// can submit that form).
bool canRaiseVehicleMeter(Map<String, dynamic>? userData) =>
    canSetVehicleMeter(userData) || hasRepairPerm(userData, kPermServiceDo);

// Manual meter change + append-only audit event, in one transaction.
// kind 'set' (admin / owner; may lower; reason required) or 'raise'
// (service form; only upward). Throws on a rule / validation failure.
Future<VehicleMeter?> writeManualVehicleMeter({
  required FirebaseFirestore db,
  required String vehicleNumber,
  required double newMeterKm,
  required String reason,
  required String kind,
  required String uid,
  required String userName,
}) async {
  final ref = vehicleMeterRef(db, vehicleNumber);
  return db.runTransaction((tx) async {
    final snap = await tx.get(ref);
    final stored = vehicleMeterFromSnap(snap, vehicleNumber);
    if (kind == 'raise' && !canRaiseMeter(stored?.meterKm, newMeterKm)) {
      throw StateError(
        'The meter is already at ${stored?.meterKm.toStringAsFixed(0)} km.',
      );
    }
    final m = manualMeter(stored, newMeterKm);
    tx.set(ref, {
      'vehicleNumber': vehicleNumber,
      'km': m.meterKm,
      'meterKm': m.meterKm,
      'offsetKm': m.offsetKm,
      'source': kMeterSourceManual,
      'updatedAt': FieldValue.serverTimestamp(),
      'updatedBy': uid,
    }, SetOptions(merge: true));
    tx.set(ref.collection(kVehicleMeterEvents).doc(), {
      'kind': kind,
      'oldMeterKm': stored?.meterKm,
      'newMeterKm': m.meterKm,
      'traccarTotalKm': stored?.traccarTotalKm,
      'offsetKm': m.offsetKm,
      'reason': reason.trim(),
      'by': uid,
      'byName': userName,
      'at': FieldValue.serverTimestamp(),
    });
    return stored;
  });
}

Future<({String uid, String name, Map<String, dynamic>? data})?> _me(
  FirebaseFirestore db,
  String? uidOverride,
) async {
  final uid = uidOverride ?? FirebaseAuth.instance.currentUser?.uid;
  if (uid == null) return null;
  final doc = await db.collection('users').doc(uid).get();
  return (
    uid: uid,
    name: (doc.data()?['name'] ?? '').toString(),
    data: doc.data(),
  );
}

// Admin / owner "Set meter" dialog. True when saved.
Future<bool> showSetVehicleMeterDialog(
  BuildContext context, {
  required FirebaseFirestore db,
  required String vehicleNumber,
  double? currentMeterKm,
  String? currentUidOverride,
}) async {
  final me = await _me(db, currentUidOverride);
  if (!context.mounted) return false;
  if (me == null || !canSetVehicleMeter(me.data)) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Only admin / owner can set the meter.')),
    );
    return false;
  }
  final kmCtrl = TextEditingController(
    text: currentMeterKm?.toStringAsFixed(0) ?? '',
  );
  final reasonCtrl = TextEditingController();
  String? error;
  var saving = false;
  final saved = await showDialog<bool>(
    context: context,
    builder: (dCtx) => StatefulBuilder(
      builder: (dCtx, setD) => AlertDialog(
        key: const ValueKey('meter-set-dialog'),
        scrollable: true,
        title: Text('Set meter — $vehicleNumber'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Now: ${currentMeterKm == null ? 'no meter yet' : '${currentMeterKm.toStringAsFixed(0)} km'}. '
                'Use this to correct the meter or set the real odometer when Traccar is far below it. '
                'Later Traccar readings continue from the new value.',
                style: AppText.caption,
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('meter-set-km'),
                controller: kmCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                ],
                decoration: const InputDecoration(labelText: 'Odometer km *'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('meter-set-reason'),
                controller: reasonCtrl,
                maxLength: 200,
                decoration: const InputDecoration(labelText: 'Reason *'),
              ),
              if (error != null)
                Text(
                  error!,
                  key: const ValueKey('meter-set-error'),
                  style: AppText.caption.copyWith(color: AppColors.danger),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(dCtx, false),
            child: const Text('CANCEL'),
          ),
          FilledButton(
            key: const ValueKey('meter-set-save'),
            onPressed: saving
                ? null
                : () async {
                    final km = double.tryParse(kmCtrl.text.trim());
                    final v = validateSetMeter(
                      newMeterKm: km,
                      reason: reasonCtrl.text,
                    );
                    if (v != null) {
                      setD(() => error = v);
                      return;
                    }
                    setD(() {
                      saving = true;
                      error = null;
                    });
                    try {
                      await writeManualVehicleMeter(
                        db: db,
                        vehicleNumber: vehicleNumber,
                        newMeterKm: km!,
                        reason: reasonCtrl.text,
                        kind: 'set',
                        uid: me.uid,
                        userName: me.name,
                      );
                      if (dCtx.mounted) Navigator.pop(dCtx, true);
                    } catch (e) {
                      setD(() {
                        saving = false;
                        error = 'Could not save: $e';
                      });
                    }
                  },
            child: const Text('SAVE'),
          ),
        ],
      ),
    ),
  );
  // Controllers are left to GC: disposing here would race the dialog's
  // closing animation, which still builds the TextFields.
  return saved == true;
}

// Service form: when the done km is above the truck's meter, offer to
// raise the meter to it (never lower). Only when a meter exists and the
// user may raise it. True when raised.
Future<bool> offerRaiseVehicleMeter(
  BuildContext context, {
  required FirebaseFirestore db,
  required String vehicleNumber,
  required double doneKm,
  String? recordNo,
  String? currentUidOverride,
}) async {
  try {
    final me = await _me(db, currentUidOverride);
    if (me == null || !canRaiseVehicleMeter(me.data)) return false;
    final meter = vehicleMeterFromSnap(
      await vehicleMeterRef(db, vehicleNumber).get(),
      vehicleNumber,
    );
    if (meter == null ||
        !canRaiseMeter(meter.meterKm, doneKm) ||
        doneKm - meter.meterKm < 1) {
      return false;
    }
    if (!context.mounted) return false;
    final yes = await showDialog<bool>(
      context: context,
      builder: (dCtx) => AlertDialog(
        key: const ValueKey('meter-raise-dialog'),
        title: const Text('Raise the meter?'),
        content: Text(
          'Done km ${doneKm.toStringAsFixed(0)} is above $vehicleNumber\'s meter '
          '(${meter.meterKm.toStringAsFixed(0)} km). Raise the meter to ${doneKm.toStringAsFixed(0)} km? '
          'Service due km for this truck are calculated from the meter.',
        ),
        actions: [
          TextButton(
            key: const ValueKey('meter-raise-no'),
            onPressed: () => Navigator.pop(dCtx, false),
            child: const Text('NO'),
          ),
          FilledButton(
            key: const ValueKey('meter-raise-yes'),
            onPressed: () => Navigator.pop(dCtx, true),
            child: const Text('RAISE METER'),
          ),
        ],
      ),
    );
    if (yes != true) return false;
    await writeManualVehicleMeter(
      db: db,
      vehicleNumber: vehicleNumber,
      newMeterKm: doneKm,
      reason:
          'Service ${recordNo ?? ''} done at ${doneKm.toStringAsFixed(0)} km'
              .replaceAll('  ', ' '),
      kind: 'raise',
      uid: me.uid,
      userName: me.name,
    );
    return true;
  } catch (e) {
    debugPrint('offerRaiseVehicleMeter($vehicleNumber): $e');
    return false;
  }
}

// ---------------- cluster ----------------

class VehicleMeterCluster extends StatefulWidget {
  final String vehicleNumber;
  // Traccar numeric device id + the truck's gpsDeviceId (uniqueId string).
  final int? traccarDeviceId;
  final String? gpsDeviceId;
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final DateTime Function()? nowOverride;
  // Tests: replaces the live /api/positions fetch.
  final Future<List<Map<String, dynamic>>> Function()? positionsFetcher;
  final bool showNextServices;
  // The parent's own Next services list (the Garage Services tab) reads the
  // meter from this cluster's single listener instead of opening another.
  final ValueChanged<double?>? onMeterKm;
  final GarageDensity density;
  const VehicleMeterCluster({
    super.key,
    required this.vehicleNumber,
    this.traccarDeviceId,
    this.gpsDeviceId,
    this.firestoreOverride,
    this.currentUidOverride,
    this.nowOverride,
    this.positionsFetcher,
    this.showNextServices = true,
    this.onMeterKm,
    this.density = kGarageDensity,
  });

  @override
  State<VehicleMeterCluster> createState() => _VehicleMeterClusterState();
}

class _VehicleMeterClusterState extends State<VehicleMeterCluster>
    with WidgetsBindingObserver {
  FirebaseFirestore get _db =>
      widget.firestoreOverride ?? FirebaseFirestore.instance;
  DateTime _now() => widget.nowOverride?.call() ?? DateTime.now();

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _sub;
  Timer? _timer;
  VehicleMeter? _meter;
  bool _meterLoaded = false;
  Map<String, dynamic>? _position;
  bool _reachable = false;
  bool _liveTried = false;
  bool _busy = false;
  bool _canSet = false;
  bool _foreground = true;
  // Shown odometer value (forward-only, interpolated while Moving) and its
  // one lightweight ticker — runs only while Moving, foreground, visible.
  OdoState? _odo;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = vehicleMeterRef(_db, widget.vehicleNumber).snapshots().listen(
      (snap) {
        if (!mounted) return;
        setState(() {
          _meter = vehicleMeterFromSnap(snap, widget.vehicleNumber);
          _meterLoaded = true;
        });
        widget.onMeterKm?.call(_meter?.meterKm);
        _onReal();
      },
      onError: (Object e) {
        debugPrint('VehicleMeterCluster(${widget.vehicleNumber}) meter: $e');
        if (mounted) setState(() => _meterLoaded = true);
        widget.onMeterKm?.call(null);
      },
    );
    _me(_db, widget.currentUidOverride)
        .then((me) {
          if (mounted && canSetVehicleMeter(me?.data)) {
            setState(() => _canSet = true);
          }
        })
        .catchError((Object _) {});
    if (widget.traccarDeviceId != null) {
      // First poll after the first frame (it checks TickerMode, which an
      // initState may not look up).
      WidgetsBinding.instance.addPostFrameCallback((_) => _poll());
      _timer = Timer.periodic(kClusterRefresh, (_) => _poll());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncTicker();
    if (_foreground) _poll();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    _timer?.cancel();
    _tick?.cancel();
    _tick = null;
    super.dispose();
  }

  // Everything derived from the latest meter + live position.
  ({
    Map attrs,
    int? kmh,
    double? speed,
    DateTime? fix,
    double? live,
    double? display,
    ClusterMotion motion,
  })
  _view(DateTime now) {
    final p = _position;
    final attrs = p?['attributes'] is Map ? p!['attributes'] as Map : const {};
    final kmh = p == null ? null : knotsToKmh(p['speed']);
    final fix = DateTime.tryParse((p?['fixTime'] ?? '').toString());
    final live = _reachable ? _liveTotal : null;
    final display = clusterDisplayKm(
      meter: _meter,
      liveTotalKm: live,
      liveGpsDeviceId: widget.gpsDeviceId,
    );
    final motion = clusterMotion(
      reachable: _reachable && p != null,
      kmh: kmh,
      fixTime: fix,
      ignition: attrs['ignition'] is bool ? attrs['ignition'] as bool : null,
      motion: attrs['motion'] is bool ? attrs['motion'] as bool : null,
      now: now,
    );
    return (
      attrs: attrs,
      kmh: kmh,
      speed: p == null ? null : knotsToKmhPrecise(p['speed']),
      fix: fix,
      live: live,
      display: display,
      motion: motion,
    );
  }

  // A real value arrived (meter snapshot or live poll): snap forward, hold
  // if it's behind the interpolation, set instantly if it's a real drop.
  void _onReal() {
    if (!mounted) return;
    final now = _now();
    final v = _view(now);
    final real = v.display;
    if (real == null) return;
    setState(() {
      _odo = odoOnReal(
        _odo,
        realKm: real,
        now: now,
        speedKmh: v.motion == ClusterMotion.moving && v.live != null
            ? (v.speed ?? 0)
            : 0,
      );
    });
    _syncTicker();
  }

  void _syncTicker() {
    final run = mounted && _foreground && (_odo?.interpolating ?? false);
    if (!run) {
      _tick?.cancel();
      _tick = null;
      return;
    }
    _tick ??= Timer.periodic(kOdoTick, (_) {
      final o = _odo;
      if (!mounted || o == null || !TickerMode.valuesOf(context).enabled) {
        return;
      }
      final next = odoOnTick(o, _now());
      if (next.shownKm != o.shownKm) setState(() => _odo = next);
    });
  }

  Future<void> _poll() async {
    final id = widget.traccarDeviceId;
    // Only while open, visible (route on top) and in the foreground.
    if (id == null ||
        _busy ||
        !mounted ||
        !_foreground ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    _busy = true;
    try {
      final positions =
          await (widget.positionsFetcher ?? GarageService.fetchLivePositions)();
      Map<String, dynamic>? mine;
      for (final p in positions) {
        if ((p['deviceId'] as num?)?.toInt() == id) mine = p;
      }
      if (mounted) {
        setState(() {
          _position = mine;
          _reachable = true;
          _liveTried = true;
        });
      }
    } catch (e) {
      debugPrint('VehicleMeterCluster(${widget.vehicleNumber}) live: $e');
      if (mounted) {
        setState(() {
          _reachable = false;
          _liveTried = true;
        });
      }
    } finally {
      _busy = false;
    }
    _onReal();
  }

  double? get _liveTotal => _position == null || widget.traccarDeviceId == null
      ? null
      : totalDistanceKmFromPositions([_position!], widget.traccarDeviceId!);

  @override
  Widget build(BuildContext context) {
    final now = _now();
    final v = _view(now);
    final attrs = v.attrs,
        kmh = v.kmh,
        fix = v.fix,
        live = v.live,
        motion = v.motion;
    final display = _odo?.shownKm ?? v.display;
    final offline =
        widget.traccarDeviceId == null ||
        (_liveTried && motion == ClusterMotion.offline);
    final stale = meterIsStale(meter: _meter, hasLive: live != null, now: now);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ClusterPanel(
          dims: GarageDims.of(widget.density),
          compact: widget.density == GarageDensity.compact,
          display: display,
          // Sub-km digit only when the value really has it: live Traccar,
          // or a meter stored with decimals (old whole-km docs: static 0).
          tenthsKnown: live != null || meterHasDecimals(_meter),
          meterLoaded: _meterLoaded,
          updatedText: _meter?.updatedAt == null
              ? 'no meter yet'
              : kmUpdatedAgoText(_meter!.updatedAt, now),
          stale: stale,
          offline: offline,
          kmh: motion == ClusterMotion.offline ? null : kmh,
          motion: motion,
          ignition: attrs['ignition'] is bool
              ? attrs['ignition'] as bool
              : null,
          fixText: fix == null
              ? 'no fix'
              : 'fix ${kmUpdatedAgoText(fix, now).replaceFirst('updated ', '')}',
          onSetMeter: _canSet
              ? () => showSetVehicleMeterDialog(
                  context,
                  db: _db,
                  vehicleNumber: widget.vehicleNumber,
                  currentMeterKm: _meter?.meterKm,
                  currentUidOverride: widget.currentUidOverride,
                )
              : null,
        ),
        if (widget.showNextServices) ...[
          const SizedBox(height: AppSpacing.md),
          VehicleNextServices(
            vehicleNumber: widget.vehicleNumber,
            meterKm: _meter?.meterKm,
            meterLoaded: _meterLoaded,
            firestoreOverride: widget.firestoreOverride,
            density: widget.density,
          ),
        ],
      ],
    );
  }
}

const Color _kClusterBg = Color(0xFF0B1220);
const Color _kClusterPanel = Color(0xFF111A2E);
const Color _kClusterGlow = Color(0xFF38BDF8);
const Color _kClusterText = Color(0xFFE2E8F0);
const Color _kClusterMuted = Color(0xFF94A3B8);

Color clusterMotionColor(ClusterMotion m) => switch (m) {
  ClusterMotion.moving => const Color(0xFF22C55E),
  ClusterMotion.idle => const Color(0xFFF59E0B),
  ClusterMotion.stopped => const Color(0xFF60A5FA),
  ClusterMotion.offline => const Color(0xFF64748B),
};

class _ClusterPanel extends StatelessWidget {
  final GarageDims dims;
  final bool compact;
  final double? display;
  final bool tenthsKnown;
  final bool meterLoaded;
  final String updatedText;
  final bool stale;
  final bool offline;
  final int? kmh;
  final ClusterMotion motion;
  final bool? ignition;
  final String fixText;
  final VoidCallback? onSetMeter;
  const _ClusterPanel({
    required this.dims,
    required this.compact,
    required this.display,
    required this.tenthsKnown,
    required this.meterLoaded,
    required this.updatedText,
    required this.stale,
    required this.offline,
    required this.kmh,
    required this.motion,
    required this.ignition,
    required this.fixText,
    required this.onSetMeter,
  });

  Widget _chip(String text, Color color, String key) => Container(
    key: ValueKey(key),
    padding: EdgeInsets.symmetric(
      horizontal: compact ? 6 : 8,
      vertical: compact ? 2 : 3,
    ),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.16),
      border: Border.all(color: color.withValues(alpha: 0.6)),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Text(
      text,
      style: TextStyle(
        color: color,
        fontSize: compact ? 10 : 11,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final setBtn = onSetMeter == null
        ? null
        : TextButton.icon(
            key: const ValueKey('meter-set'),
            onPressed: onSetMeter,
            style: TextButton.styleFrom(
              foregroundColor: _kClusterGlow,
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 40),
              textStyle: TextStyle(
                fontSize: compact ? 12 : 14,
                fontWeight: FontWeight.w700,
              ),
            ),
            icon: const Icon(Icons.edit_outlined, size: 16),
            label: const Text('SET METER'),
          );
    final odometer = Column(
      key: const ValueKey('meter-odometer'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'ODOMETER',
          style: TextStyle(
            color: _kClusterMuted,
            fontSize: compact ? 10 : 11,
            letterSpacing: 1.4,
            fontWeight: FontWeight.w700,
          ),
        ),
        SizedBox(height: compact ? 4 : 6),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              OdometerDigits(
                km: meterLoaded ? display : null,
                showTenths: true,
                tenthsKnown: tenthsKnown,
                digitHeight: dims.digitHeight,
              ),
              const SizedBox(width: 6),
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  'km',
                  style: TextStyle(
                    color: _kClusterMuted,
                    fontSize: compact ? 12 : 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
        SizedBox(height: compact ? 4 : 8),
        Wrap(
          spacing: 6,
          runSpacing: compact ? 2 : 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              updatedText,
              key: const ValueKey('meter-updated'),
              style: TextStyle(
                color: _kClusterMuted,
                fontSize: compact ? 11 : 12,
              ),
            ),
            if (stale) _chip('STALE', const Color(0xFFF59E0B), 'meter-stale'),
            if (offline)
              _chip('OFFLINE', const Color(0xFF94A3B8), 'meter-offline'),
            // Compact: Set meter sits on this line instead of its own row.
            if (compact && setBtn != null) setBtn,
          ],
        ),
      ],
    );
    final speed = Row(
      key: const ValueKey('meter-speed'),
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: dims.gaugeW,
          height: dims.gaugeH,
          child: CustomPaint(
            painter: _SpeedArcPainter(
              kmh: kmh ?? 0,
              color: clusterMotionColor(motion),
            ),
          ),
        ),
        SizedBox(width: compact ? 8 : 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  kmh == null ? '--' : '$kmh',
                  key: const ValueKey('meter-kmh'),
                  style: TextStyle(
                    color: _kClusterText,
                    fontSize: dims.kmhFont,
                    fontWeight: FontWeight.w800,
                    height: 1,
                  ),
                ),
                const SizedBox(width: 4),
                const Text(
                  'km/h',
                  style: TextStyle(color: _kClusterMuted, fontSize: 12),
                ),
              ],
            ),
            SizedBox(height: compact ? 4 : 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _chip(
                  clusterMotionLabel(motion).toUpperCase(),
                  clusterMotionColor(motion),
                  'meter-motion',
                ),
                if (ignition != null)
                  _chip(
                    ignition! ? 'IGN ON' : 'IGN OFF',
                    ignition! ? const Color(0xFF22C55E) : _kClusterMuted,
                    'meter-ignition',
                  ),
              ],
            ),
            SizedBox(height: compact ? 2 : 4),
            Text(
              fixText,
              key: const ValueKey('meter-fix'),
              style: TextStyle(
                color: _kClusterMuted,
                fontSize: compact ? 10.5 : 11,
              ),
            ),
          ],
        ),
      ],
    );
    return Container(
      key: const ValueKey('meter-cluster'),
      constraints: const BoxConstraints(maxWidth: 760),
      padding: EdgeInsets.all(dims.clusterPad),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [_kClusterBg, _kClusterPanel],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(compact ? 16 : 18),
        border: Border.all(color: _kClusterGlow.withValues(alpha: 0.35)),
        boxShadow: [
          BoxShadow(
            color: _kClusterGlow.withValues(alpha: 0.18),
            blurRadius: 18,
            spreadRadius: 1,
          ),
        ],
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          // Compact: odometer and speed side by side from ~330 px (a phone).
          final wide = c.maxWidth >= (compact ? 330 : 520);
          final rowBtn = compact ? null : setBtn;
          if (wide) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: odometer),
                    SizedBox(width: compact ? 10 : 16),
                    speed,
                  ],
                ),
                if (rowBtn != null)
                  Align(alignment: Alignment.centerRight, child: rowBtn),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              odometer,
              SizedBox(height: compact ? 8 : 12),
              Divider(color: _kClusterGlow.withValues(alpha: 0.2), height: 1),
              SizedBox(height: compact ? 8 : 12),
              speed,
              if (rowBtn != null)
                Align(alignment: Alignment.centerRight, child: rowBtn),
            ],
          );
        },
      ),
    );
  }
}

// Odometer counter: 7 whole-km wheels and, with [showTenths], one 100 m
// wheel (lighter, after a dot). Wheels only roll FORWARD — when the value
// goes up each changed digit rolls up (the tenth wheel fast, so 9 -> 0
// carries into the km digits); a lower value is set instantly. Reduced
// motion: always instant. Reusable — showTenths defaults to false.
class OdometerDigits extends StatefulWidget {
  final double? km;
  final bool showTenths;
  // False = the value only has whole-km precision: the tenth wheel shows a
  // static 0 (never invented).
  final bool tenthsKnown;
  // Wheel height; widths and font scale with it (38 = the original size).
  final double digitHeight;
  const OdometerDigits({
    super.key,
    required this.km,
    this.showTenths = false,
    this.tenthsKnown = true,
    this.digitHeight = 38,
  });

  @override
  State<OdometerDigits> createState() => _OdometerDigitsState();
}

class _OdometerDigitsState extends State<OdometerDigits> {
  bool _forward = true;

  @override
  void didUpdateWidget(covariant OdometerDigits old) {
    super.didUpdateWidget(old);
    final a = old.km, b = widget.km;
    _forward =
        a == null || b == null || odometerTenthsKm(b) >= odometerTenthsKm(a);
  }

  double get _k => widget.digitHeight / 38;

  Widget _box({required Widget child, bool tenth = false}) => Container(
    width: (tenth ? 22 : 26) * _k,
    height: widget.digitHeight,
    margin: const EdgeInsets.symmetric(horizontal: 1.5),
    decoration: BoxDecoration(
      color: tenth ? const Color(0xFFE2E8F0) : Colors.black,
      borderRadius: BorderRadius.circular(5),
      border: Border.all(
        color: _kClusterGlow.withValues(alpha: tenth ? 0.5 : 0.25),
      ),
    ),
    child: ClipRect(child: child),
  );

  @override
  Widget build(BuildContext context) {
    final km = widget.km;
    final digits = odometerDigits(km);
    final animate = _forward && km != null;
    final wholeDur = animate ? fuelDur(context, 380) : Duration.zero;
    final tenthDur = animate && widget.tenthsKnown
        ? fuelDur(context, 200)
        : Duration.zero;
    final tenth = km == null
        ? null
        : (widget.tenthsKnown ? odometerTenthDigit(km) : 0);
    final wholeStyle = TextStyle(
      color: _kClusterText,
      fontSize: 24 * _k,
      fontWeight: FontWeight.w700,
      fontFeatures: const [FontFeature.tabularFigures()],
      shadows: const [Shadow(color: Color(0x9938BDF8), blurRadius: 8)],
    );
    return Row(
      key: const ValueKey('meter-digits'),
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < digits.length; i++)
          _box(
            child: OdometerWheel(
              keyPrefix: 'meter-digit-$i',
              symbol: digits[i],
              duration: wholeDur,
              style: wholeStyle,
            ),
          ),
        if (widget.showTenths) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              '.',
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                color: _kClusterMuted,
                fontSize: 24 * _k,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          _box(
            tenth: true,
            child: OdometerWheel(
              keyPrefix: 'meter-tenth',
              symbol: tenth == null ? '-' : '$tenth',
              duration: tenthDur,
              style: TextStyle(
                color: widget.tenthsKnown
                    ? const Color(0xFFB91C1C)
                    : const Color(0xFF94A3B8),
                fontSize: 22 * _k,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

// One wheel. When [symbol] changes with a non-zero [duration] the old
// symbol rolls up and out while the new one rolls in from below; with
// Duration.zero it just changes.
class OdometerWheel extends StatefulWidget {
  final String keyPrefix;
  final String symbol;
  final Duration duration;
  final TextStyle style;
  const OdometerWheel({
    super.key,
    required this.keyPrefix,
    required this.symbol,
    required this.duration,
    required this.style,
  });

  @override
  State<OdometerWheel> createState() => _OdometerWheelState();
}

class _OdometerWheelState extends State<OdometerWheel>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    value: 1,
  );
  late String _from = widget.symbol;

  @override
  void didUpdateWidget(covariant OdometerWheel old) {
    super.didUpdateWidget(old);
    if (old.symbol == widget.symbol) return;
    if (widget.duration == Duration.zero) {
      _c.stop();
      _c.value = 1;
      _from = widget.symbol;
      return;
    }
    _from = _c.isAnimating ? _from : old.symbol;
    _c.duration = widget.duration;
    _c.forward(from: 0).whenCompleteOrCancel(() {
      if (mounted) setState(() => _from = widget.symbol);
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  // A gauge: digits don't follow the system text scale (they'd clip).
  Widget _face(String s) => Center(
    key: ValueKey('${widget.keyPrefix}-$s'),
    child: Text(s, style: widget.style, textScaler: TextScaler.noScaling),
  );

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        if (_c.value >= 1 || _from == widget.symbol) {
          return _face(widget.symbol);
        }
        final t = kFuelCurve.transform(_c.value);
        return LayoutBuilder(
          builder: (context, box) {
            final h = box.maxHeight.isFinite ? box.maxHeight : 38.0;
            return Stack(
              fit: StackFit.expand,
              children: [
                Transform.translate(
                  offset: Offset(0, -t * h),
                  child: _face(_from),
                ),
                Transform.translate(
                  offset: Offset(0, (1 - t) * h),
                  child: _face(widget.symbol),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _SpeedArcPainter extends CustomPainter {
  final int kmh;
  final Color color;
  const _SpeedArcPainter({required this.kmh, required this.color});
  static const double maxKmh = 120;

  @override
  void paint(Canvas canvas, Size size) {
    final r = math.min(size.width / 2, size.height) - 6;
    final center = Offset(size.width / 2, size.height - 4);
    final rect = Rect.fromCircle(center: center, radius: r);
    final base = Paint()
      ..color = _kClusterMuted.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 7
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, math.pi, math.pi, false, base);
    final frac = (kmh / maxKmh).clamp(0.0, 1.0);
    if (frac > 0) {
      final fg = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round
        ..maskFilter = const MaskFilter.blur(BlurStyle.solid, 2);
      canvas.drawArc(rect, math.pi, math.pi * frac, false, fg);
    }
  }

  @override
  bool shouldRepaint(_SpeedArcPainter old) =>
      old.kmh != kmh || old.color != color;
}

// ---------------- next services ----------------

String serviceDueLabel(ServiceItemDue d) {
  if (d.oneTimeDone) return 'Done';
  switch (d.status) {
    case ServiceItemDueStatus.overdue:
      return 'Overdue';
    case ServiceItemDueStatus.missed:
      return 'Missed';
    case ServiceItemDueStatus.dueSoon:
      return 'Due soon';
    case ServiceItemDueStatus.kmUnknown:
      return 'Km unknown';
    case ServiceItemDueStatus.neverServiced:
      return 'Never serviced';
    default:
      return 'OK';
  }
}

Color serviceDueColor(ServiceItemDue d) {
  switch (d.status) {
    case ServiceItemDueStatus.overdue:
    case ServiceItemDueStatus.missed:
      return AppColors.danger;
    case ServiceItemDueStatus.dueSoon:
    case ServiceItemDueStatus.kmUnknown:
      return AppColors.warning;
    default:
      return AppColors.success;
  }
}

// Progress from the previous milestone to the next one (0..1).
double serviceDueProgress(ServiceItemDue d, double? meterKm) {
  final due = d.milestoneKm, interval = d.intervalKm;
  if (d.oneTimeDone) return 1;
  if (due == null || interval == null || interval <= 0 || meterKm == null) {
    return 0;
  }
  final prev = math.max(0.0, due - interval);
  final span = due - prev;
  if (span <= 0) return 1;
  return ((meterKm - prev) / span).clamp(0.0, 1.0);
}

// The truck's schedules, due on its meter (fetchServiceItemsDueForVehicle
// — the same function the Overview / Truck Profile / service form use).
// Re-loaded when the meter moves by >= 5 km.
class VehicleNextServices extends StatefulWidget {
  final String vehicleNumber;
  final double? meterKm;
  final bool meterLoaded;
  final FirebaseFirestore? firestoreOverride;
  final GarageDensity density;
  const VehicleNextServices({
    super.key,
    required this.vehicleNumber,
    required this.meterKm,
    this.meterLoaded = true,
    this.firestoreOverride,
    this.density = kGarageDensity,
  });

  @override
  State<VehicleNextServices> createState() => _VehicleNextServicesState();
}

class _VehicleNextServicesState extends State<VehicleNextServices> {
  Future<List<ServiceItemDue>>? _future;
  double? _loadedAt;
  bool _loadedOnce = false;

  void _maybeLoad() {
    if (!widget.meterLoaded) return;
    final m = widget.meterKm;
    final moved =
        _loadedOnce && (m == null) != (_loadedAt == null) ||
        (m != null && _loadedAt != null && (m - _loadedAt!).abs() >= 5);
    if (_loadedOnce && !moved) return;
    _loadedOnce = true;
    _loadedAt = m;
    _future = fetchServiceItemsDueForVehicle(
      widget.vehicleNumber,
      currentKm: m,
      db: widget.firestoreOverride,
    );
  }

  @override
  void initState() {
    super.initState();
    _maybeLoad();
  }

  @override
  void didUpdateWidget(covariant VehicleNextServices old) {
    super.didUpdateWidget(old);
    _maybeLoad();
  }

  @override
  Widget build(BuildContext context) {
    final f = _future;
    return Column(
      key: const ValueKey('meter-next-services'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'NEXT SERVICES',
          style: AppText.caption.copyWith(
            fontWeight: FontWeight.w800,
            letterSpacing: 1.1,
          ),
        ),
        const SizedBox(height: 6),
        if (f == null)
          const LinearProgressIndicator(minHeight: 2)
        else
          FutureBuilder<List<ServiceItemDue>>(
            future: f,
            builder: (context, snap) {
              if (snap.hasError) {
                return Text(
                  'Could not load schedules: ${snap.error}',
                  style: AppText.caption,
                );
              }
              if (!snap.hasData) {
                return const LinearProgressIndicator(minHeight: 2);
              }
              final list = snap.data!;
              if (list.isEmpty) {
                return Text(
                  'No service schedules for this truck.',
                  style: AppText.caption,
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [for (final d in list) _row(d)],
              );
            },
          ),
      ],
    );
  }

  Widget _row(ServiceItemDue d) {
    final color = serviceDueColor(d);
    final rem = d.kmRemaining;
    final remText = d.oneTimeDone
        ? 'done'
        : rem == null
        ? 'km unknown'
        : rem < 0
        ? '${(-rem).toStringAsFixed(0)} km over'
        : '${rem.toStringAsFixed(0)} km left';
    final dueText =
        'Due ${d.milestoneKm == null ? '-' : '${d.milestoneKm!.toStringAsFixed(0)} km'}'
        '${d.lastDoneKm == null ? '' : ' · last ${d.lastDoneKm!.toStringAsFixed(0)} km'}';
    final awaiting = d.provisional == ServiceProvisionalState.awaitingApproval;
    final remStyle = AppText.caption.copyWith(
      color: rem != null && rem < 0 && !d.oneTimeDone
          ? AppColors.danger
          : AppColors.textSecondary,
      fontWeight: FontWeight.w700,
    );
    final bar = TweenAnimationBuilder<double>(
      tween: Tween(end: serviceDueProgress(d, widget.meterKm)),
      duration: fuelDur(context, 500),
      curve: kFuelCurve,
      builder: (_, v, _) => ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: v,
          minHeight: widget.density == GarageDensity.compact ? 4 : 5,
          color: color,
          backgroundColor: AppColors.border,
        ),
      ),
    );
    if (widget.density == GarageDensity.compact) {
      // One line + a thin bar (~40 px a row).
      final dims = GarageDims.of(widget.density);
      return Container(
        key: ValueKey('meter-next-${d.itemId}'),
        margin: const EdgeInsets.only(bottom: 4),
        padding: EdgeInsets.fromLTRB(
          10,
          dims.nextRowPadV,
          10,
          dims.nextRowPadV,
        ),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Flexible(
                  child: Text(
                    d.itemName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.body.copyWith(
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    dueText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.caption.copyWith(fontSize: 11.5),
                  ),
                ),
                if (awaiting)
                  Container(
                    key: ValueKey('meter-next-awaiting-${d.itemId}'),
                    margin: const EdgeInsets.only(left: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.successBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      'AWAITING',
                      style: AppText.caption.copyWith(
                        color: AppColors.success,
                        fontWeight: FontWeight.w800,
                        fontSize: 9.5,
                      ),
                    ),
                  ),
                const SizedBox(width: 6),
                Text(
                  serviceDueLabel(d),
                  style: AppText.caption.copyWith(
                    color: color,
                    fontWeight: FontWeight.w800,
                    fontSize: 11.5,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  remText,
                  key: ValueKey('meter-next-remaining-${d.itemId}'),
                  style: remStyle.copyWith(fontSize: 11.5),
                ),
              ],
            ),
            const SizedBox(height: 4),
            bar,
          ],
        ),
      );
    }
    return Container(
      key: ValueKey('meter-next-${d.itemId}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  d.itemName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.body.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (d.provisional == ServiceProvisionalState.awaitingApproval)
                Container(
                  key: ValueKey('meter-next-awaiting-${d.itemId}'),
                  margin: const EdgeInsets.only(left: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.successBg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'AWAITING APPROVAL',
                    style: AppText.caption.copyWith(
                      color: AppColors.success,
                      fontWeight: FontWeight.w800,
                      fontSize: 10,
                    ),
                  ),
                ),
              const SizedBox(width: 6),
              Text(
                serviceDueLabel(d),
                style: AppText.caption.copyWith(
                  color: color,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: Text(
                  dueText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.caption,
                ),
              ),
              Text(
                remText,
                key: ValueKey('meter-next-remaining-${d.itemId}'),
                style: remStyle,
              ),
            ],
          ),
          const SizedBox(height: 6),
          bar,
        ],
      ),
    );
  }
}
