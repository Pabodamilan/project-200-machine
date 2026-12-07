// Fuel Vouchers — screens + Firestore access. Pure maths / permissions live
// in fuel_logic.dart. Every query is bounded (single-field filter or a date
// range + limit); screens load with get() and refresh after a change — no
// long-lived streams.
import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_theme.dart';
import 'fuel_logic.dart';
import 'main.dart'
    show
        kVehicleKmCacheCollection,
        normalizeVehicleKmCacheId,
        colomboWallClock,
        currentUserExportLabel,
        kDailyCheckTimezone,
        exportDataTable,
        pushWebAware,
        vehicleMatchKey,
        displayNameFor,
        UserDirectoryBuilder;
import 'widgets/data_table_view.dart';
import 'widgets/table_export.dart' show buildTableExport, exportTablePdf, exportTablePng;

// ---------------- data ----------------
typedef FuelGpsKmFetcher = Future<GpsKmReading?> Function(Map<String, dynamic> truck);

// Latest km for a truck from Firestore ONLY (vehicle_km_cache, kept fresh
// by clients that already load Traccar — see TraccarKmCacheWriter). One
// single-doc listener per open screen; no Traccar call, no waiting. Emits
// null when there is no cached km (or the read fails). fixTime = the
// cache's updatedAt, so isGpsKmStale's 15-minute rule applies unchanged.
Stream<GpsKmReading?> watchTruckKmCache(FirebaseFirestore db, String truckNumber) => db
    .collection(kVehicleKmCacheCollection)
    .doc(normalizeVehicleKmCacheId(truckNumber))
    .snapshots()
    .map((d) {
      final r = truckKmFromCacheDoc(d.data());
      return r == null ? null : GpsKmReading(r.km, r.updatedAt);
    })
    .transform(StreamTransformer<GpsKmReading?, GpsKmReading?>.fromHandlers(
      handleError: (e, st, sink) => sink.add(null),
    ));

class FuelDuplicateVoucherException implements Exception {
  final String voucherNo;
  const FuelDuplicateVoucherException(this.voucherNo);
  @override
  String toString() => 'Voucher $voucherNo already exists.';
}

class FuelRepo {
  final FirebaseFirestore db;
  FuelRepo(this.db);

  CollectionReference<Map<String, dynamic>> get vouchersRef => db.collection('fuel_vouchers');
  CollectionReference<Map<String, dynamic>> get fillsRef => db.collection('fuel_fills');

  List<FuelFill> _fills(QuerySnapshot<Map<String, dynamic>> s) =>
      [for (final d in s.docs) FuelFill.fromMap(d.id, d.data())];

  Future<List<FuelVoucher>> activeVouchers() async {
    final s = await vouchersRef.where('status', isEqualTo: 'active').limit(20).get();
    final out = [for (final d in s.docs) FuelVoucher.fromMap(d.id, d.data())];
    out.sort((a, b) => (b.issuedDate ?? DateTime(0)).compareTo(a.issuedDate ?? DateTime(0)));
    return out;
  }

  Future<List<FuelVoucher>> recentVouchers({int limit = 50}) async {
    final s = await vouchersRef.orderBy('issuedDate', descending: true).limit(limit).get();
    return [for (final d in s.docs) FuelVoucher.fromMap(d.id, d.data())];
  }

  Future<FuelVoucher?> voucher(String id) async {
    final d = await vouchersRef.doc(id).get();
    return d.exists ? FuelVoucher.fromMap(d.id, d.data()!) : null;
  }

  Future<List<FuelFill>> fillsForVoucher(String voucherId) async =>
      _fills(await fillsRef.where('voucherId', isEqualTo: voucherId).limit(500).get());

  CollectionReference<Map<String, dynamic>> get notesRef => db.collection('fuel_voucher_notes');

  // Fills of several vouchers: whereIn (single field) in chunks of 30.
  Future<List<FuelFill>> fillsForVouchers(Iterable<String> voucherIds) async {
    final ids = voucherIds.toSet().toList();
    final out = <FuelFill>[];
    for (var i = 0; i < ids.length; i += 30) {
      final chunk = ids.sublist(i, math.min(i + 30, ids.length));
      out.addAll(_fills(await fillsRef.where('voucherId', whereIn: chunk).limit(2000).get()));
    }
    return out;
  }

  Future<Map<String, int>> noteCountsForVouchers(Iterable<String> voucherIds) async {
    final ids = voucherIds.toSet().toList();
    final counts = <String, int>{};
    for (var i = 0; i < ids.length; i += 30) {
      final chunk = ids.sublist(i, math.min(i + 30, ids.length));
      final s = await notesRef.where('voucherId', whereIn: chunk).limit(500).get();
      for (final d in s.docs) {
        final v = (d.data()['voucherId'] ?? '').toString();
        counts[v] = (counts[v] ?? 0) + 1;
      }
    }
    return counts;
  }

  Future<List<FuelVoucherNote>> notesForVoucher(String voucherId) async {
    final s = await notesRef.where('voucherId', isEqualTo: voucherId).limit(200).get();
    final out = [for (final d in s.docs) FuelVoucherNote.fromMap(d.id, d.data())];
    out.sort((a, b) => (b.createdAt ?? DateTime(9999)).compareTo(a.createdAt ?? DateTime(9999)));
    return out;
  }

  // Append-only; idempotent on the client-generated [noteId].
  Future<bool> addVoucherNote({
    required String noteId,
    required FuelVoucher voucher,
    required String text,
    double? amount,
    String? category,
    required String uid,
    required String name,
  }) async {
    final ref = notesRef.doc(noteId);
    if ((await ref.get()).exists) return false;
    final balance = summarizeVoucher(voucher, await fillsForVoucher(voucher.id)).balance;
    final err = validateBalanceNote(text: text, amount: amount, balance: balance);
    if (err != null) throw StateError(err);
    return db.runTransaction<bool>((tx) async {
      if ((await tx.get(ref)).exists) return false;
      tx.set(ref, {
        'voucherId': voucher.id,
        'voucherNo': voucher.voucherNo,
        'text': text.trim(),
        if (amount != null) 'amount': roundMoney(amount),
        'category': ?category,
        'balanceAtNote': balance,
        'createdByUid': uid,
        'createdByName': name,
        'createdAt': FieldValue.serverTimestamp(),
      });
      return true;
    });
  }

  Future<List<FuelFill>> fillsInRange(DateTime start, DateTime end, {int limit = 1000}) async => _fills(
        await fillsRef
            .where('filledAt', isGreaterThanOrEqualTo: Timestamp.fromDate(start))
            .where('filledAt', isLessThan: Timestamp.fromDate(end))
            .orderBy('filledAt', descending: true)
            .limit(limit)
            .get(),
      );

  Future<List<FuelFill>> fillsForTruck(String vehicleId, {int limit = 100}) async => _fills(
        await fillsRef
            .where('vehicleId', isEqualTo: vehicleId)
            .orderBy('filledAt', descending: true)
            .limit(limit)
            .get(),
      );

  Future<String> createVoucher({
    required String voucherNo,
    required String station,
    required double totalAmount,
    required DateTime issuedDate,
    DateTime? expiryDate,
    String note = '',
    required String uid,
    required String name,
  }) async {
    final ref = vouchersRef.doc(voucherDocId(voucherNo));
    await db.runTransaction((tx) async {
      final existing = await tx.get(ref);
      if (existing.exists) throw FuelDuplicateVoucherException(voucherNo.trim());
      tx.set(ref, {
        'voucherNo': voucherNo.trim(),
        'voucherNoKey': voucherNoKey(voucherNo),
        'station': station.trim(),
        'totalAmount': roundMoney(totalAmount),
        'issuedDate': Timestamp.fromDate(issuedDate),
        if (expiryDate != null) 'expiryDate': Timestamp.fromDate(expiryDate),
        'status': 'active',
        'note': note.trim(),
        'createdByUid': uid,
        'createdByName': name,
        'createdAt': FieldValue.serverTimestamp(),
      });
    });
    return ref.id;
  }

  Future<void> setVoucherStatus(String id, String status, {String? reason, required String uid, required String name}) =>
      vouchersRef.doc(id).update({
        'status': status,
        if (status == 'void') 'voidReason': reason ?? '',
        if (status == 'void') 'voidedByUid': uid,
        if (status == 'void') 'voidedByName': name,
        if (status == 'closed') 'closedByName': name,
        'statusChangedAt': FieldValue.serverTimestamp(),
      });

  // Idempotent on the client-generated [fillId]: a second submit of the
  // same id is a no-op (returns false).
  Future<bool> recordFill({
    required String fillId,
    required FuelVoucher voucher,
    required Map<String, dynamic> truck,
    required String vehicleId,
    required double litres,
    required double amount,
    required bool fullTank,
    required double? kmAtFill,
    required String kmSource,
    required bool kmStale,
    required DateTime filledAt,
    required String uid,
    required String name,
    String note = '',
    // Extra fields (e.g. fuelEntryId when created from the old Fuel Entry).
    Map<String, dynamic> extra = const {},
  }) async {
    final ref = fillsRef.doc(fillId);
    // Already saved (retry / double submit): nothing to do — checked before
    // the balance, which already includes this fill.
    if ((await ref.get()).exists) return false;
    // Fresh voucher read: a voucher closed / voided since the screen loaded
    // must not take new fills.
    voucher = await this.voucher(voucher.id) ?? voucher;
    final summary = summarizeVoucher(voucher, await fillsForVoucher(voucher.id));
    final err = validateFill(
      litres: litres,
      amount: amount,
      voucherBalance: summary.balance,
      voucherActive: voucher.isActive,
    );
    if (err != null) throw StateError(err);
    return db.runTransaction<bool>((tx) async {
      if ((await tx.get(ref)).exists) return false;
      tx.set(ref, {
        'voucherId': voucher.id,
        'voucherNo': voucher.voucherNo,
        'vehicleId': vehicleId,
        'vehicleNumber': (truck['truckNumber'] ?? '').toString(),
        'litres': litres,
        'amount': roundMoney(amount),
        'pricePerLitre': pricePerLitre(amount, litres),
        'fullTank': fullTank,
        'kmAtFill': kmAtFill,
        'kmSource': kmSource,
        'kmStale': kmStale,
        'filledAt': Timestamp.fromDate(filledAt),
        'enteredByUid': uid,
        'enteredByName': name,
        'createdAt': FieldValue.serverTimestamp(),
        'status': 'ok',
        if (note.trim().isNotEmpty)
          'note': note.trim().length > kFuelFillNoteMax
              ? note.trim().substring(0, kFuelFillNoteMax)
              : note.trim(),
        ...extra,
      });
      return true;
    });
  }

  Future<void> voidFill(String fillId, String reason, {required String uid, required String name}) =>
      fillsRef.doc(fillId).update({
        'status': 'void',
        'voidReason': reason.trim(),
        'voidedByUid': uid,
        'voidedByName': name,
        'voidedAt': FieldValue.serverTimestamp(),
      });
}

class FuelUser {
  final String uid;
  final String name;
  final Set<String> perms;
  // Void vouchers / fills: admin / owner only.
  final bool canVoid;
  const FuelUser(this.uid, this.name, this.perms, {this.canVoid = false});
  bool get canView => perms.contains(kPermFuelView);
  bool get canEnter => perms.contains(kPermFuelEnter);
  bool get canManage => perms.contains(kPermFuelManage);
}

Future<FuelUser> loadFuelUser(FirebaseFirestore db, String? uidOverride) async {
  final uid = uidOverride ?? FirebaseAuth.instance.currentUser?.uid;
  if (uid == null) return const FuelUser('', '', {});
  try {
    final d = (await db.collection('users').doc(uid).get()).data();
    return FuelUser(uid, (d?['name'] ?? '').toString(), effectiveFuelPerms(d), canVoid: canVoidFuel(d));
  } catch (_) {
    return FuelUser(uid, '', const {});
  }
}

// ---------------- motion helpers ----------------
bool fuelMotion(BuildContext context) => !(MediaQuery.maybeOf(context)?.disableAnimations ?? false);
const Curve kFuelCurve = Curves.easeOutCubic;
Duration fuelDur(BuildContext context, [int ms = 300]) =>
    fuelMotion(context) ? Duration(milliseconds: ms) : Duration.zero;

class FuelBalanceBar extends StatelessWidget {
  final double ratio; // used / total
  final Color color;
  const FuelBalanceBar({super.key, required this.ratio, required this.color});
  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: fuelMotion(context) ? 0 : ratio, end: ratio),
      duration: fuelDur(context, 350),
      curve: kFuelCurve,
      builder: (context, v, _) => ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          key: const ValueKey('fuel-balance-bar'),
          value: v,
          minHeight: 6,
          backgroundColor: AppColors.border,
          valueColor: AlwaysStoppedAnimation(color),
        ),
      ),
    );
  }
}

class FuelCountUp extends StatelessWidget {
  final double value;
  final String Function(double) format;
  final TextStyle? style;
  const FuelCountUp({super.key, required this.value, required this.format, this.style});
  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(begin: fuelMotion(context) ? 0 : value, end: value),
        duration: fuelDur(context, 350),
        curve: kFuelCurve,
        builder: (context, v, _) =>
            Text(format(v), style: style, maxLines: 1, softWrap: false, overflow: TextOverflow.fade),
      );
}

// Fades / slides in once; only the first ~10 items are staggered.
class FuelAppear extends StatelessWidget {
  final int index;
  final Widget child;
  const FuelAppear({super.key, required this.index, required this.child});
  @override
  Widget build(BuildContext context) {
    if (!fuelMotion(context)) return child;
    final delay = math.min(index, 10) * 30;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 220 + delay),
      curve: kFuelCurve,
      builder: (context, t, c) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, (1 - t) * 8), child: c),
      ),
      child: child,
    );
  }
}

class FuelChip extends StatelessWidget {
  final String label;
  final Color color;
  const FuelChip(this.label, this.color, {super.key});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(label, style: TextStyle(fontSize: 10.5, color: color, fontWeight: FontWeight.w600)),
      );
}

class FuelCheckChip extends StatelessWidget {
  final List<String> reasons;
  const FuelCheckChip(this.reasons, {super.key});
  @override
  Widget build(BuildContext context) => Tooltip(
        message: reasons.join(', '),
        child: const FuelChip('Check', AppColors.warning, key: ValueKey('fuel-check-chip')),
      );
}

class FuelSparkline extends StatelessWidget {
  final List<double> values;
  const FuelSparkline(this.values, {super.key});
  @override
  Widget build(BuildContext context) => SizedBox(
        height: 36,
        child: CustomPaint(painter: _SparkPainter(values), size: Size.infinite),
      );
}

class _SparkPainter extends CustomPainter {
  final List<double> v;
  _SparkPainter(this.v);
  @override
  void paint(Canvas canvas, Size size) {
    if (v.length < 2) return;
    final lo = v.reduce(math.min), hi = v.reduce(math.max);
    final span = (hi - lo).abs() < 1e-9 ? 1.0 : hi - lo;
    final path = Path();
    for (var i = 0; i < v.length; i++) {
      final x = size.width * i / (v.length - 1);
      final y = size.height - (v[i] - lo) / span * (size.height - 4) - 2;
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = AppColors.primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_SparkPainter old) => old.v != v;
}

const TextStyle _small = TextStyle(fontSize: 12, color: AppColors.textSecondary);
const TextStyle _title = TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700);

String _l(double v) => '${v.toStringAsFixed(v == v.roundToDouble() ? 0 : 1)} L';

// ---------------- voucher card ----------------
class FuelVoucherCard extends StatelessWidget {
  final FuelVoucher voucher;
  final VoucherSummary summary;
  final DateTime now;
  final VoidCallback? onTap;
  const FuelVoucherCard({super.key, required this.voucher, required this.summary, required this.now, this.onTap});

  @override
  Widget build(BuildContext context) {
    final barColor = summary.exhausted
        ? AppColors.danger
        : summary.low
            ? AppColors.warning
            : AppColors.success;
    return Material(
      color: AppColors.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: const BorderSide(color: AppColors.border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(children: [
                Expanded(child: Text(voucher.voucherNo, style: _title, overflow: TextOverflow.ellipsis)),
                AnimatedSwitcher(
                  duration: fuelDur(context, 250),
                  child: summary.exhausted
                      ? const FuelChip('Exhausted', AppColors.danger, key: ValueKey('fuel-chip-exhausted'))
                      : summary.low
                          ? const FuelChip('Low balance', AppColors.warning, key: ValueKey('fuel-chip-low'))
                          : voucher.isExpired(now)
                              ? const FuelChip('Expired', AppColors.danger, key: ValueKey('fuel-chip-expired'))
                              : const SizedBox.shrink(),
                ),
              ]),
              Text(voucher.station, style: _small, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 6),
              FuelBalanceBar(ratio: summary.usedRatio, color: barColor),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(
                  child: FuelCountUp(
                    key: ValueKey('fuel-voucher-balance-${voucher.id}'),
                    value: summary.balance,
                    format: formatRs,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                ),
                Flexible(
                  child: Text('of ${formatRs(summary.total)}',
                      style: _small, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ]),
              const SizedBox(height: 2),
              Text(
                '${_l(summary.litres)} · ${summary.trucks} truck${summary.trucks == 1 ? '' : 's'}'
                '${voucher.expiryDate == null ? '' : ' · exp ${colomboYmd(voucher.expiryDate!)}'}',
                style: _small,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------- home ----------------
enum FuelRangeKind { thisMonth, lastMonth, custom }

class FuelVouchersScreen extends StatefulWidget {
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final FuelGpsKmFetcher? gpsKmOverride;
  final DateTime Function()? nowOverride;
  const FuelVouchersScreen({
    super.key,
    this.firestoreOverride,
    this.currentUidOverride,
    this.gpsKmOverride,
    this.nowOverride,
  });
  @override
  State<FuelVouchersScreen> createState() => _FuelVouchersScreenState();
}

class _FuelVouchersScreenState extends State<FuelVouchersScreen> with SingleTickerProviderStateMixin {
  late final FuelRepo _repo = FuelRepo(widget.firestoreOverride ?? FirebaseFirestore.instance);
  late final TabController _tabs = TabController(length: 3, vsync: this);
  FuelUser? _user;
  bool _loading = true;
  String? _error;
  List<FuelVoucher> _active = const [];
  Map<String, VoucherSummary> _summaries = const {};
  List<FuelVoucher> _vouchers = const [];
  List<FuelFill> _rangeFills = const [];
  List<FuelFill> _lookbackFills = const [];
  Map<String, int> _noteCounts = const {};
  String? _fillsVoucherFilter; // null = all vouchers
  FuelRangeKind _rangeKind = FuelRangeKind.thisMonth;
  late ({DateTime start, DateTime end}) _range;
  final _fillsCtl = DataTableController<FuelFill>();
  final _trucksCtl = DataTableController<TruckFuelStats>();

  DateTime get _now => (widget.nowOverride ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _range = colomboMonthRange(_now);
    _tabs.addListener(() {
      if (!_tabs.indexIsChanging && mounted) setState(() {});
    });
    _init();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    _user = await loadFuelUser(_repo.db, widget.currentUidOverride);
    if (!mounted) return;
    if (_user!.canView) {
      await _load();
    } else {
      setState(() => _loading = false);
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final active = await _repo.activeVouchers();
      final all = await _repo.recentVouchers();
      final listed = {for (final v in [...active, ...all]) v.id: v};
      // Balance / notes for every listed voucher: batched whereIn reads.
      final fills = await _repo.fillsForVouchers(listed.keys);
      final noteCounts = await _repo.noteCountsForVouchers(listed.keys);
      final sums = {for (final v in listed.values) v.id: summarizeVoucher(v, fills)};
      final lookbackStart = _range.start.subtract(const Duration(days: 90));
      final lookback = await _repo.fillsInRange(lookbackStart, _range.end);
      if (!mounted) return;
      setState(() {
        _active = active;
        _summaries = sums;
        _noteCounts = noteCounts;
        _vouchers = all;
        _lookbackFills = lookback;
        _rangeFills = lookback
            .where((f) => !f.filledAt.isBefore(_range.start) && f.filledAt.isBefore(_range.end))
            .toList();
      });
    } catch (e) {
      if (mounted) setState(() => _error = e is FirebaseException ? e.code : '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _setRange(FuelRangeKind k) async {
    if (k == FuelRangeKind.custom) {
      final w = _now.toUtc().add(kColomboOffset);
      final picked = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2024),
        lastDate: DateTime(w.year, w.month, w.day),
      );
      if (picked == null) return;
      _range = colomboDaysRange(picked.start, picked.end);
    } else {
      _range = colomboMonthRange(_now, offset: k == FuelRangeKind.lastMonth ? -1 : 0);
    }
    setState(() => _rangeKind = k);
    await _load();
  }

  Future<void> _recordFill() async {
    final saved = await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (_) => RecordFuelFillScreen(
        firestoreOverride: widget.firestoreOverride,
        currentUidOverride: widget.currentUidOverride,
        gpsKmOverride: widget.gpsKmOverride,
        nowOverride: widget.nowOverride,
      ),
    ));
    if (saved == true) await _load();
  }

  Future<void> _createVoucher() async {
    final created = await showCreateFuelVoucherDialog(context, repo: _repo, user: _user!, now: _now);
    if (created == true) await _load();
  }

  void _openVoucher(FuelVoucher v) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => FuelVoucherDetailScreen(
        voucherId: v.id,
        firestoreOverride: widget.firestoreOverride,
        currentUidOverride: widget.currentUidOverride,
        nowOverride: widget.nowOverride,
      ),
    ));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final u = _user;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Fuel Vouchers'),
        actions: [
          if (u != null && u.canManage)
            IconButton(
              key: const ValueKey('fuel-new-voucher'),
              tooltip: 'New voucher',
              icon: const Icon(Icons.add_card, size: kMobileIconSize),
              onPressed: _createVoucher,
            ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh, size: kMobileIconSize),
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      floatingActionButton: u != null && u.canEnter && _active.isNotEmpty
          ? FloatingActionButton.extended(
              key: const ValueKey('fuel-record-fill'),
              onPressed: _recordFill,
              icon: const Icon(Icons.local_gas_station, size: kMobileIconSize),
              label: const Text('Record fill'),
            )
          : null,
      body: u == null
          ? const Center(child: CircularProgressIndicator())
          : !u.canView
              ? const Center(child: Text('No access to Fuel Vouchers.', key: ValueKey('fuel-no-access')))
              : Column(
                  children: [
                    if (_loading) const LinearProgressIndicator(minHeight: 2),
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text('Could not load: $_error', style: const TextStyle(color: AppColors.danger)),
                      ),
                    SizedBox(
                      height: 132,
                      child: _active.isEmpty
                          ? Center(
                              child: Text(
                                _loading ? '' : 'No active vouchers${u.canManage ? ' — add one with +' : ''}',
                                key: const ValueKey('fuel-no-active'),
                                style: _small,
                              ),
                            )
                          : ListView.separated(
                              key: const ValueKey('fuel-active-vouchers'),
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
                              itemCount: _active.length,
                              separatorBuilder: (_, _) => const SizedBox(width: 8),
                              itemBuilder: (context, i) => SizedBox(
                                width: 230,
                                child: FuelAppear(
                                  index: i,
                                  child: FuelVoucherCard(
                                    key: ValueKey('fuel-voucher-card-${_active[i].id}'),
                                    voucher: _active[i],
                                    summary: _summaries[_active[i].id]!,
                                    now: _now,
                                    onTap: () => _openVoucher(_active[i]),
                                  ),
                                ),
                              ),
                            ),
                    ),
                    TabBar(
                      controller: _tabs,
                      labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      tabs: const [
                        Tab(height: 38, text: 'Vouchers'),
                        Tab(height: 38, text: 'Fills'),
                        Tab(height: 38, text: 'Trucks'),
                      ],
                    ),
                    if (_tabs.index > 0) _rangeBar(),
                    Expanded(
                      child: AnimatedSwitcher(
                        duration: fuelDur(context, 220),
                        switchInCurve: kFuelCurve,
                        child: KeyedSubtree(
                          key: ValueKey('fuel-tab-${_tabs.index}'),
                          child: switch (_tabs.index) {
                            0 => _vouchersTab(),
                            1 => _fillsTab(),
                            _ => _trucksTab(),
                          },
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }

  Widget _rangeBar() => Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
        child: Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final k in FuelRangeKind.values)
              ChoiceChip(
                key: ValueKey('fuel-range-${k.name}'),
                visualDensity: VisualDensity.compact,
                label: Text(switch (k) {
                  FuelRangeKind.thisMonth => 'This month',
                  FuelRangeKind.lastMonth => 'Last month',
                  FuelRangeKind.custom => 'Custom',
                }),
                selected: _rangeKind == k,
                onSelected: (_) => _setRange(k),
              ),
            Text('${colomboYmd(_range.start)} – ${colomboYmd(_range.end.subtract(const Duration(seconds: 1)))}',
                style: _small),
          ],
        ),
      );

  Widget _vouchersTab() {
    if (_vouchers.isEmpty) return const Center(child: Text('No vouchers yet.', style: _small));
    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: _vouchers.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final v = _vouchers[i];
        final s = _summaries[v.id];
        return FuelAppear(
          index: i,
          child: ListTile(
            key: ValueKey('fuel-voucher-row-${v.id}'),
            dense: true,
            visualDensity: VisualDensity.compact,
            contentPadding: EdgeInsets.zero,
            title: Text('${v.voucherNo} · ${v.station}', style: const TextStyle(fontSize: 13)),
            subtitle: Text(
              '${formatRs(v.totalAmount)} · ${v.issuedDate == null ? '-' : colomboYmd(v.issuedDate!)}'
              '${s == null ? '' : ' · balance ${formatRs(s.balance)}'}',
              style: _small,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (s != null && balanceNoteMissing(v, s, _noteCounts[v.id] ?? 0)) ...[
                  FuelChip('Balance note missing', AppColors.warning, key: ValueKey('fuel-note-missing-${v.id}')),
                  const SizedBox(width: 4),
                ],
                FuelChip(
                  v.status,
                  v.status == 'active' ? AppColors.success : v.status == 'void' ? AppColors.danger : AppColors.textSecondary,
                ),
              ],
            ),
            onTap: () => _openVoucher(v),
          ),
        );
      },
    );
  }

  Widget _fillsTab() {
    final voucherNos = <String, String>{
      for (final f in _rangeFills) f.voucherId: f.voucherNo,
      for (final v in _vouchers) v.id: v.voucherNo,
    };
    final fills = _rangeFills
        .where((f) => _fillsVoucherFilter == null || f.voucherId == _fillsVoucherFilter)
        .toList()
      ..sort((a, b) => b.filledAt.compareTo(a.filledAt));
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: DropdownButton<String?>(
              key: const ValueKey('fuel-fills-voucher-filter'),
              value: _fillsVoucherFilter,
              isDense: true,
              style: const TextStyle(fontSize: 12.5, color: AppColors.textPrimary),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('All vouchers')),
                for (final e in voucherNos.entries)
                  DropdownMenuItem<String?>(value: e.key, child: Text('Voucher ${e.value}')),
              ],
              onChanged: (v) => setState(() => _fillsVoucherFilter = v),
            ),
          ),
        ),
        DataTableToolbar(
          searchHint: 'Search truck',
          onExport: (f) => exportDataTable<FuelFill>(
            context,
            format: f,
            controller: _fillsCtl,
            title: 'Fuel Fills',
            db: widget.firestoreOverride,
            uid: widget.currentUidOverride,
            filters: [
              'Dates: ${colomboYmd(_range.start)} – ${colomboYmd(_range.end.subtract(const Duration(seconds: 1)))}',
              'Voucher: ${_fillsVoucherFilter == null ? 'All' : voucherNos[_fillsVoucherFilter]}',
            ],
          ),
        ),
        Expanded(
          child: DataTableView<FuelFill>(
            key: const ValueKey('fuel-fills-table'),
            columns: fuelFillColumns(intervals: intervalsByEndFill(_lookbackFills), db: _repo.db),
            rows: fills,
            controller: _fillsCtl,
            rowKey: (f) => f.id,
            onRowTap: (f) => showFuelFillSheet(context, fill: f, repo: _repo, user: _user!, onChanged: _load),
            emptyState: const Center(child: Text('No fills in this range.', style: _small)),
          ),
        ),
      ],
    );
  }

  Widget _trucksTab() {
    final stats = truckFuelStats(_lookbackFills, start: _range.start, end: _range.end)
        .where((s) => s.litresInRange > 0 || s.lastFill != null && !s.lastFill!.filledAt.isBefore(_range.start))
        .toList();
    return Column(
      children: [
        DataTableToolbar(
          searchHint: 'Search truck',
          onExport: (f) => exportDataTable<TruckFuelStats>(
            context,
            format: f,
            controller: _trucksCtl,
            title: 'Fuel by Truck',
            db: widget.firestoreOverride,
            uid: widget.currentUidOverride,
            filters: ['Dates: ${colomboYmd(_range.start)} – ${colomboYmd(_range.end.subtract(const Duration(seconds: 1)))}'],
          ),
        ),
        Expanded(
          child: DataTableView<TruckFuelStats>(
            key: const ValueKey('fuel-trucks-table'),
            columns: fuelTruckColumns(),
            rows: stats,
            controller: _trucksCtl,
            rowKey: (s) => s.vehicleId,
            onRowTap: (s) => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => TruckFuelHistoryScreen(
                vehicleId: s.vehicleId,
                vehicleNumber: s.vehicleNumber,
                firestoreOverride: widget.firestoreOverride,
              ),
            )),
            emptyState: const Center(child: Text('No truck fills in this range.', style: _small)),
          ),
        ),
      ],
    );
  }
}

// All fill columns (screen + export). [intervals]: fill id -> the
// full-to-full interval ending at it (km/L). Voided fills show a "Void"
// chip and their reason; totals elsewhere already exclude them.
// "Entered by" is the CURRENT users/{uid} name ([db]'s directory), else the
// name stored on the fill.
List<DataTableColumn<FuelFill>> fuelFillColumns({Map<String, FuelInterval> intervals = const {}, FirebaseFirestore? db}) {
  DataTableColumn<FuelFill> t(String label, double w, String Function(FuelFill) v,
          {int Function(FuelFill, FuelFill)? cmp, bool num = false, bool isDate = false}) =>
      DataTableColumn<FuelFill>(
        label: label,
        width: w,
        numeric: num,
        isDate: isDate,
        cellBuilder: (_, f) => Text(
          v(f),
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12.5, decoration: f.isVoid ? TextDecoration.lineThrough : null),
        ),
        compare: cmp ?? (a, b) => v(a).compareTo(v(b)),
        exportValue: v,
      );
  return [
    t('Date', 118, (f) => colomboYmdHm(f.filledAt), cmp: (a, b) => a.filledAt.compareTo(b.filledAt), isDate: true),
    t('Truck', 100, (f) => f.vehicleNumber),
    t('Voucher', 100, (f) => f.voucherNo),
    t('Litres', 70, (f) => f.litres.toStringAsFixed(2), cmp: (a, b) => a.litres.compareTo(b.litres), num: true),
    t('Rs', 100, (f) => formatRs(f.amount), cmp: (a, b) => a.amount.compareTo(b.amount), num: true),
    t('Rs/L', 70, (f) => (f.pricePerLitre ?? 0).toStringAsFixed(2), num: true),
    t('Full', 50, (f) => f.fullTank ? 'Yes' : 'No'),
    t('Km', 90, (f) => formatKm(f.kmAtFill), cmp: (a, b) => (a.kmAtFill ?? 0).compareTo(b.kmAtFill ?? 0), num: true),
    t('km/L', 60, (f) => f.isVoid ? '-' : formatKmPerL(intervals[f.id]?.kmPerL),
        cmp: (a, b) => (intervals[a.id]?.kmPerL ?? 0).compareTo(intervals[b.id]?.kmPerL ?? 0), num: true),
    t('Km src', 80, (f) => '${f.kmSource}${f.kmStale ? ' (stale)' : ''}'),
    t('Entered by', 100, (f) => displayNameFor(f.enteredByUid, f.enteredByName, db: db, fallback: '')),
    t('Note', 140, (f) => f.note.isEmpty ? '-' : f.note),
    DataTableColumn<FuelFill>(
      label: 'Status',
      width: 64,
      cellBuilder: (_, f) => f.isVoid
          ? FuelChip('Void', AppColors.danger, key: ValueKey('fuel-void-chip-${f.id}'))
          : const Text('ok', style: TextStyle(fontSize: 12.5)),
      compare: (a, b) => a.status.compareTo(b.status),
      exportValue: (f) => f.isVoid ? 'Void' : 'ok',
    ),
    t('Void reason', 120, (f) => f.isVoid ? (f.voidReason.isEmpty ? '-' : f.voidReason) : ''),
  ];
}

List<DataTableColumn<TruckFuelStats>> fuelTruckColumns() {
  String trend(FuelTrend t) => switch (t) {
        FuelTrend.up => '↑',
        FuelTrend.down => '↓',
        FuelTrend.flat => '→',
        FuelTrend.none => '-',
      };
  DataTableColumn<TruckFuelStats> t(String label, double w, String Function(TruckFuelStats) v,
          {int Function(TruckFuelStats, TruckFuelStats)? cmp, bool num = false}) =>
      DataTableColumn<TruckFuelStats>(
        label: label,
        width: w,
        numeric: num,
        cellBuilder: (_, s) => Text(v(s), overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
        compare: cmp ?? (a, b) => v(a).compareTo(v(b)),
        exportValue: v,
      );
  return [
    t('Truck', 100, (s) => s.vehicleNumber),
    t('Last fill', 118, (s) => s.lastFill == null ? '-' : colomboYmdHm(s.lastFill!.filledAt)),
    t('Litres', 70, (s) => s.litresInRange.toStringAsFixed(1), cmp: (a, b) => a.litresInRange.compareTo(b.litresInRange), num: true),
    t('Rs', 100, (s) => formatRs(s.amountInRange), cmp: (a, b) => a.amountInRange.compareTo(b.amountInRange), num: true),
    t('km/L (last 3)', 90, (s) => formatKmPerL(s.avgKmPerLLast3), num: true),
    t('km/L (all)', 80, (s) => formatKmPerL(s.avgKmPerLOverall), num: true),
    t('Trend', 56, (s) => trend(s.trend)),
    DataTableColumn<TruckFuelStats>(
      label: 'Check',
      width: 64,
      cellBuilder: (_, s) => s.checkCount == 0
          ? const Text('-', style: TextStyle(fontSize: 12.5))
          : FuelCheckChip([for (final i in s.intervals) ...i.checkReasons]),
      compare: (a, b) => a.checkCount.compareTo(b.checkCount),
      exportValue: (s) => s.checkCount == 0 ? '-' : 'Check (${s.checkCount})',
    ),
  ];
}

// ---------------- create voucher ----------------
Future<bool?> showCreateFuelVoucherDialog(BuildContext context,
    {required FuelRepo repo, required FuelUser user, required DateTime now}) {
  final no = TextEditingController();
  final station = TextEditingController();
  final total = TextEditingController();
  final note = TextEditingController();
  final w = now.toUtc().add(kColomboOffset);
  var issued = DateTime(w.year, w.month, w.day);
  DateTime? expiry;
  String? error;
  var saving = false;
  return showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setD) => AlertDialog(
        title: const Text('New fuel voucher', style: TextStyle(fontSize: 16)),
        content: SizedBox(
          width: 360,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const ValueKey('fuel-voucher-no'),
                  controller: no,
                  textCapitalization: TextCapitalization.characters,
                  decoration: const InputDecoration(labelText: 'Voucher no.', isDense: true),
                ),
                TextField(
                  key: const ValueKey('fuel-voucher-station'),
                  controller: station,
                  decoration: const InputDecoration(labelText: 'Station', isDense: true),
                ),
                TextField(
                  key: const ValueKey('fuel-voucher-total'),
                  controller: total,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'Total (Rs)', isDense: true),
                ),
                const SizedBox(height: 6),
                Row(children: [
                  Expanded(
                    child: TextButton.icon(
                      onPressed: () async {
                        final d = await showDatePicker(
                            context: ctx, firstDate: DateTime(2024), lastDate: DateTime(2100), initialDate: issued);
                        if (d != null) setD(() => issued = d);
                      },
                      icon: const Icon(Icons.event, size: 16),
                      label: Text('Issued ${issued.toIso8601String().substring(0, 10)}',
                          style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  Expanded(
                    child: TextButton.icon(
                      onPressed: () async {
                        final d = await showDatePicker(
                            context: ctx, firstDate: issued, lastDate: DateTime(2100), initialDate: expiry ?? issued);
                        setD(() => expiry = d);
                      },
                      icon: const Icon(Icons.event_busy, size: 16),
                      label: Text(expiry == null ? 'No expiry' : 'Exp ${expiry!.toIso8601String().substring(0, 10)}',
                          style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                ]),
                TextField(
                  controller: note,
                  decoration: const InputDecoration(labelText: 'Note (optional)', isDense: true),
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(error!, key: const ValueKey('fuel-voucher-error'),
                        style: const TextStyle(color: AppColors.danger, fontSize: 12)),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            key: const ValueKey('fuel-voucher-save'),
            onPressed: saving
                ? null
                : () async {
                    final amount = double.tryParse(total.text.trim());
                    if (no.text.trim().isEmpty || station.text.trim().isEmpty) {
                      setD(() => error = 'Voucher no. and station are required.');
                      return;
                    }
                    if (amount == null || amount <= 0) {
                      setD(() => error = 'Enter the total in Rs (more than 0).');
                      return;
                    }
                    setD(() {
                      saving = true;
                      error = null;
                    });
                    try {
                      await repo.createVoucher(
                        voucherNo: no.text,
                        station: station.text,
                        totalAmount: amount,
                        issuedDate: colomboDayStart(issued.year, issued.month, issued.day),
                        expiryDate: expiry == null
                            ? null
                            : colomboDayStart(expiry!.year, expiry!.month, expiry!.day + 1)
                                .subtract(const Duration(seconds: 1)),
                        note: note.text,
                        uid: user.uid,
                        name: user.name,
                      );
                      if (ctx.mounted) Navigator.pop(ctx, true);
                    } catch (e) {
                      setD(() {
                        saving = false;
                        error = e is FuelDuplicateVoucherException
                            ? e.toString()
                            : 'Not saved: ${e is FirebaseException ? e.code : e}';
                      });
                    }
                  },
            child: const Text('CREATE'),
          ),
        ],
      ),
    ),
  );
}

// ---------------- fill sheet (detail + void) ----------------
Future<void> showFuelFillSheet(BuildContext context,
    {required FuelFill fill, required FuelRepo repo, required FuelUser user, required Future<void> Function() onChanged}) {
  return showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${fill.vehicleNumber} · ${colomboYmdHm(fill.filledAt)}', style: _title),
            const SizedBox(height: 4),
            Text('Voucher ${fill.voucherNo} · ${fill.litres.toStringAsFixed(2)} L · ${formatRs(fill.amount)}'
                ' · Rs/L ${(fill.pricePerLitre ?? 0).toStringAsFixed(2)}'),
            Text('${fill.fullTank ? 'Full tank' : 'Partial'} · ${formatKm(fill.kmAtFill)} (${fill.kmSource}'
                '${fill.kmStale ? ', stale' : ''}) · by '
                '${displayNameFor(fill.enteredByUid, fill.enteredByName, db: repo.db, fallback: '')}',
                style: _small),
            if (fill.note.isNotEmpty) Text('Note: ${fill.note}', style: _small),
            if (fill.isVoid)
              Text('VOID${fill.voidReason.isEmpty ? '' : ' — ${fill.voidReason}'}',
                  style: const TextStyle(color: AppColors.danger, fontWeight: FontWeight.bold)),
            if (!fill.isVoid && user.canVoid)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  key: const ValueKey('fuel-fill-void'),
                  onPressed: () async {
                    final reason = await _askReason(ctx, 'Void this fill?');
                    if (reason == null) return;
                    await repo.voidFill(fill.id, reason, uid: user.uid, name: user.name);
                    if (ctx.mounted) Navigator.pop(ctx);
                    await onChanged();
                  },
                  icon: const Icon(Icons.block, size: 16, color: AppColors.danger),
                  label: const Text('Void', style: TextStyle(color: AppColors.danger)),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

Future<String?> _askReason(BuildContext context, String title) {
  final c = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title, style: const TextStyle(fontSize: 16)),
      content: TextField(
        key: const ValueKey('fuel-reason'),
        controller: c,
        decoration: const InputDecoration(labelText: 'Reason (required)', isDense: true),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        ElevatedButton(
          key: const ValueKey('fuel-reason-ok'),
          onPressed: () {
            if (c.text.trim().isNotEmpty) Navigator.pop(ctx, c.text.trim());
          },
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

// ---------------- record fill ----------------
class RecordFuelFillScreen extends StatefulWidget {
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final FuelGpsKmFetcher? gpsKmOverride;
  final DateTime Function()? nowOverride;
  const RecordFuelFillScreen({
    super.key,
    this.firestoreOverride,
    this.currentUidOverride,
    this.gpsKmOverride,
    this.nowOverride,
  });
  @override
  State<RecordFuelFillScreen> createState() => _RecordFuelFillScreenState();
}

class _RecordFuelFillScreenState extends State<RecordFuelFillScreen> {
  late final FuelRepo _repo = FuelRepo(widget.firestoreOverride ?? FirebaseFirestore.instance);
  // Client-generated id, fixed for this screen: a double submit / retry
  // writes the same doc at most once.
  late final String _fillId = _repo.fillsRef.doc().id;
  final _litres = TextEditingController();
  final _amount = TextEditingController();
  final _manualKm = TextEditingController();
  final _note = TextEditingController();
  bool _noteOpen = false;
  FuelUser? _user;
  List<FuelVoucher> _vouchers = const [];
  Map<String, VoucherSummary> _sums = const {};
  FuelVoucher? _voucher;
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _trucks = const [];
  QueryDocumentSnapshot<Map<String, dynamic>>? _truck;
  FuelFill? _lastFill;
  GpsKmReading? _gps;
  bool _gpsLoading = false;
  bool _fullTank = true;
  late DateTime _filledAt;
  bool _saving = false;
  bool _done = false;
  String? _error;

  DateTime get _now => (widget.nowOverride ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _filledAt = _now;
    _init();
  }

  @override
  void dispose() {
    _litres.dispose();
    _amount.dispose();
    _manualKm.dispose();
    _note.dispose();
    _kmSub?.cancel();
    super.dispose();
  }

  Future<void> _init() async {
    final user = await loadFuelUser(_repo.db, widget.currentUidOverride);
    final vouchers = await _repo.activeVouchers();
    final sums = <String, VoucherSummary>{};
    for (final v in vouchers) {
      sums[v.id] = summarizeVoucher(v, await _repo.fillsForVoucher(v.id));
    }
    final trucks = (await _repo.db.collection('trucks').get()).docs
      ..sort((a, b) {
        final ac = a.data()['isCompanyTruck'] == true ? 0 : 1;
        final bc = b.data()['isCompanyTruck'] == true ? 0 : 1;
        if (ac != bc) return ac.compareTo(bc);
        return (a.data()['truckNumber'] ?? '').toString().compareTo((b.data()['truckNumber'] ?? '').toString());
      });
    if (!mounted) return;
    setState(() {
      _user = user;
      _vouchers = vouchers;
      _sums = sums;
      // Pre-selected only when there is exactly one active voucher.
      _voucher = vouchers.length == 1 ? vouchers.single : null;
      _trucks = trucks;
    });
  }

  bool get _gpsStale =>
      _gps == null || isGpsKmStale(_gps!, now: _now, previousFillKm: _lastFill?.kmAtFill);

  // Live km for the selected truck (one listener; replaced on truck change,
  // cancelled in dispose).
  StreamSubscription<GpsKmReading?>? _kmSub;
  bool _kmLoaded = false;

  Future<void> _selectTruck(QueryDocumentSnapshot<Map<String, dynamic>> t) async {
    await _kmSub?.cancel();
    _kmSub = null;
    setState(() {
      _truck = t;
      _lastFill = null;
      _gps = null;
      _kmLoaded = false;
      _gpsLoading = widget.gpsKmOverride != null;
      _manualKm.clear();
    });
    final override = widget.gpsKmOverride;
    if (override == null) {
      _kmSub = watchTruckKmCache(_repo.db, (t.data()['truckNumber'] ?? '').toString()).listen((r) {
        if (!mounted || _truck?.id != t.id) return;
        setState(() {
          _gps = r;
          _kmLoaded = true;
        });
      });
    }
    final last = (await _repo.fillsForTruck(t.id, limit: 5)).where((f) => !f.isVoid).toList()
      ..sort((a, b) => b.filledAt.compareTo(a.filledAt));
    final gps = override == null ? null : await override(t.data());
    if (!mounted || _truck?.id != t.id) return;
    setState(() {
      _lastFill = last.isEmpty ? null : last.first;
      if (override != null) {
        _gps = gps;
        _kmLoaded = true;
      }
      _gpsLoading = false;
    });
  }

  Future<void> _pickTruck() async {
    final picked = await showModalBottomSheet<QueryDocumentSnapshot<Map<String, dynamic>>>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _TruckPickerSheet(trucks: _trucks),
    );
    if (picked != null) await _selectTruck(picked);
  }

  Future<void> _pickDateTime() async {
    final w = _filledAt.toUtc().add(kColomboOffset);
    final d = await showDatePicker(
      context: context,
      firstDate: DateTime(2024),
      lastDate: DateTime(w.year, w.month, w.day + 1),
      initialDate: DateTime(w.year, w.month, w.day),
    );
    if (d == null || !mounted) return;
    final t = await showTimePicker(context: context, initialTime: TimeOfDay(hour: w.hour, minute: w.minute));
    if (t == null) return;
    setState(() => _filledAt = DateTime.utc(d.year, d.month, d.day, t.hour, t.minute).subtract(kColomboOffset));
  }

  Future<void> _save() async {
    if (_saving || _done) return;
    final v = _voucher, t = _truck, u = _user;
    if (v == null || t == null || u == null) {
      setState(() => _error = 'Choose a voucher and a truck.');
      return;
    }
    final litres = double.tryParse(_litres.text.trim());
    final amount = double.tryParse(_amount.text.trim());
    final err = validateFill(litres: litres, amount: amount, voucherBalance: _sums[v.id]?.balance ?? 0);
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    final manual = double.tryParse(_manualKm.text.trim());
    final useManual = _gpsStale && manual != null;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await _repo.recordFill(
        fillId: _fillId,
        voucher: v,
        truck: t.data(),
        vehicleId: t.id,
        litres: litres!,
        amount: amount!,
        fullTank: _fullTank,
        kmAtFill: useManual ? manual : _gps?.km,
        kmSource: useManual ? 'manual' : 'gps',
        kmStale: !useManual && _gpsStale,
        filledAt: _filledAt,
        uid: u.uid,
        name: u.name,
        note: _note.text,
      );
      if (!mounted) return;
      setState(() => _done = true);
      await Future<void>.delayed(fuelDur(context, 650));
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e is StateError ? e.message : 'Not saved: ${e is FirebaseException ? e.code : e}';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final litres = double.tryParse(_litres.text.trim());
    final amount = double.tryParse(_amount.text.trim());
    final ppl = litres == null || amount == null ? null : pricePerLitre(amount, litres);
    final bal = _voucher == null ? null : _sums[_voucher!.id]?.balance;
    final kmSince = (_gps != null && _lastFill?.kmAtFill != null) ? _gps!.km - _lastFill!.kmAtFill! : null;
    return Scaffold(
      appBar: AppBar(title: const Text('Record fuel fill')),
      body: Stack(
        children: [
          ListView(
            padding: const EdgeInsets.all(12),
            children: [
              const Text('Voucher', style: _title),
              const SizedBox(height: 4),
              if (_user != null && _vouchers.isEmpty)
                const Text('No active vouchers.', key: ValueKey('fuel-fill-no-voucher'), style: _small),
              Wrap(
                key: const ValueKey('fuel-fill-voucher-picker'),
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final v in _vouchers) _voucherOption(v),
                ],
              ),
              if (_voucher == null && _vouchers.length > 1)
                const Padding(
                  padding: EdgeInsets.only(top: 4),
                  child: Text('Choose the voucher used for this fill.',
                      key: ValueKey('fuel-fill-choose-voucher'), style: TextStyle(fontSize: 12, color: AppColors.warning)),
                ),
              if (bal != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'Balance ${formatRs(bal)}'
                    '${amount == null ? '' : ' · Balance after: ${formatRs(bal - amount)}'}',
                    key: const ValueKey('fuel-fill-balance'),
                    style: TextStyle(
                      fontSize: 12,
                      color: amount != null && bal - amount < -kMoneyEpsilon ? AppColors.danger : AppColors.textSecondary,
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('fuel-fill-truck'),
                onPressed: _trucks.isEmpty ? null : _pickTruck,
                icon: const Icon(Icons.local_shipping, size: 18),
                label: Text(_truck == null ? 'Choose truck' : (_truck!.data()['truckNumber'] ?? '').toString()),
              ),
              if (_truck != null) _truckInfo(kmSince),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('fuel-fill-litres'),
                    controller: _litres,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: 'Litres', isDense: true),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('fuel-fill-amount'),
                    controller: _amount,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: 'Amount (Rs)', isDense: true),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ]),
              const SizedBox(height: 4),
              Text(ppl == null ? 'Price/L: -' : 'Price/L: ${ppl.toStringAsFixed(2)}',
                  key: const ValueKey('fuel-fill-ppl'), style: _small),
              SwitchListTile(
                key: const ValueKey('fuel-fill-full'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('Full tank', style: TextStyle(fontSize: 13)),
                value: _fullTank,
                onChanged: (v) => setState(() => _fullTank = v),
              ),
              AnimatedSize(
                duration: fuelDur(context, 220),
                curve: kFuelCurve,
                alignment: Alignment.topLeft,
                child: _noteOpen
                    ? TextField(
                        key: const ValueKey('fuel-fill-note'),
                        controller: _note,
                        maxLength: kFuelFillNoteMax,
                        maxLines: 2,
                        minLines: 1,
                        decoration: const InputDecoration(labelText: 'Note (optional)', isDense: true),
                      )
                    : Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          key: const ValueKey('fuel-fill-note-toggle'),
                          onPressed: () => setState(() => _noteOpen = true),
                          icon: const Icon(Icons.notes, size: 16),
                          label: const Text('Add note', style: TextStyle(fontSize: 12.5)),
                        ),
                      ),
              ),
              TextButton.icon(
                key: const ValueKey('fuel-fill-when'),
                onPressed: _pickDateTime,
                icon: const Icon(Icons.schedule, size: 16),
                label: Text('${colomboYmdHm(_filledAt)} (Colombo)', style: const TextStyle(fontSize: 12.5)),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(_error!, key: const ValueKey('fuel-fill-error'),
                      style: const TextStyle(color: AppColors.danger, fontSize: 12.5)),
                ),
              const SizedBox(height: 10),
              if (_user != null && _user!.canEnter)
              SizedBox(
                height: 42,
                child: ElevatedButton(
                  key: const ValueKey('fuel-fill-save'),
                  onPressed: _saving || _done || _voucher == null ? null : _save,
                  child: _saving && !_done
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('SAVE FILL'),
                ),
              ),
            ],
          ),
          if (_done)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black26,
                child: Center(
                  child: TweenAnimationBuilder<double>(
                    tween: Tween(begin: fuelMotion(context) ? 0.6 : 1, end: 1),
                    duration: fuelDur(context, 300),
                    curve: Curves.easeOutBack,
                    builder: (context, s, _) => Transform.scale(
                      scale: s,
                      child: const CircleAvatar(
                        key: ValueKey('fuel-fill-success'),
                        radius: 30,
                        backgroundColor: AppColors.success,
                        child: Icon(Icons.check, color: Colors.white, size: 34),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _voucherOption(FuelVoucher v) {
    final s = _sums[v.id];
    final selected = _voucher?.id == v.id;
    return ChoiceChip(
      key: ValueKey('fuel-fill-voucher-${v.id}'),
      visualDensity: VisualDensity.compact,
      selected: selected,
      onSelected: (_) => setState(() => _voucher = v),
      label: ConstrainedBox(
        // Long voucher / station names ellipsize instead of overflowing.
        constraints: BoxConstraints(maxWidth: math.max(120, MediaQuery.sizeOf(context).width - 90)),
        child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text('${v.voucherNo} · ${v.station} · ${formatRs(s?.balance ?? 0)}',
                style: const TextStyle(fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          if (s != null && (s.low || s.exhausted)) ...[
            const SizedBox(width: 4),
            FuelChip(s.exhausted ? 'Exhausted' : 'Low', s.exhausted ? AppColors.danger : AppColors.warning,
                key: ValueKey('fuel-fill-voucher-low-${v.id}')),
          ],
        ],
        ),
      ),
    );
  }

  Widget _truckInfo(double? kmSince) {
    final last = _lastFill;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            last == null
                ? 'Last fill: none (first fill)'
                : 'Last fill: ${colomboYmd(last.filledAt)}, ${last.litres.toStringAsFixed(1)} L, ${formatKm(last.kmAtFill)}',
            key: const ValueKey('fuel-fill-last'),
            style: _small,
          ),
          if (_gpsLoading) const LinearProgressIndicator(minHeight: 2),
          if (!_gpsLoading && _gps != null)
            Text(
                'GPS km now: ${formatKm(_gps!.km)}'
                '${_gps!.fixTime == null ? '' : ' (${kmUpdatedAgoText(_gps!.fixTime, _now)})'}'
                '${kmSince == null ? '' : ' · Km since last fill: ${kmSince.round()} km'}',
                key: const ValueKey('fuel-fill-gps'),
                style: _small),
          if (!_gpsLoading && _kmLoaded && _gpsStale) ...[
            Container(
              key: const ValueKey('fuel-fill-gps-notice'),
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(color: AppColors.warningBg, borderRadius: BorderRadius.circular(6)),
              child: Text(
                _gps == null
                    ? 'No km yet for this truck — enter the odometer km.'
                    : 'GPS km stale (old fix or not moving since the last fill) — enter the odometer km, or leave empty to save the GPS value flagged.',
                style: const TextStyle(fontSize: 12),
              ),
            ),
            TextField(
              key: const ValueKey('fuel-fill-manual-km'),
              controller: _manualKm,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Odometer km (manual)', isDense: true),
            ),
          ],
        ],
      ),
    );
  }
}

class _TruckPickerSheet extends StatefulWidget {
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> trucks;
  const _TruckPickerSheet({required this.trucks});
  @override
  State<_TruckPickerSheet> createState() => _TruckPickerSheetState();
}

class _TruckPickerSheetState extends State<_TruckPickerSheet> {
  String _q = '';
  @override
  Widget build(BuildContext context) {
    final list = widget.trucks
        .where((t) => vehicleMatchKey((t.data()['truckNumber'] ?? '').toString()).contains(vehicleMatchKey(_q)))
        .toList();
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.7,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(10),
              child: TextField(
                key: const ValueKey('fuel-truck-search'),
                autofocus: true,
                inputFormatters: [FilteringTextInputFormatter.deny(RegExp(r'\n'))],
                decoration: const InputDecoration(prefixIcon: Icon(Icons.search, size: 18), hintText: 'Search truck', isDense: true),
                onChanged: (v) => setState(() => _q = v),
              ),
            ),
            Expanded(
              child: ListView(
                children: [
                  for (final t in list)
                    ListTile(
                      key: ValueKey('fuel-truck-${t.data()['truckNumber']}'),
                      dense: true,
                      leading: const Icon(Icons.local_shipping, size: 18),
                      title: Text((t.data()['truckNumber'] ?? '').toString()),
                      subtitle: Text(t.data()['isCompanyTruck'] == true ? 'Company' : 'Private / not set', style: _small),
                      onTap: () => Navigator.pop(context, t),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------- voucher detail ----------------
class FuelVoucherDetailScreen extends StatefulWidget {
  final String voucherId;
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final DateTime Function()? nowOverride;
  // Test seam (e.g. a repo whose queries fail) — production omits it.
  final FuelRepo? repoOverride;
  const FuelVoucherDetailScreen({
    super.key,
    required this.voucherId,
    this.firestoreOverride,
    this.currentUidOverride,
    this.nowOverride,
    this.repoOverride,
  });
  @override
  State<FuelVoucherDetailScreen> createState() => _FuelVoucherDetailScreenState();
}

class _FuelVoucherDetailScreenState extends State<FuelVoucherDetailScreen> with SingleTickerProviderStateMixin {
  // Fills (default) | Trucks | Notes.
  // Rebuild on every change so the tab content switches right on tap.
  late final TabController _tabs = TabController(length: 3, vsync: this)
    ..addListener(() {
      if (mounted) setState(() {});
    });

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  late final FuelRepo _repo =
      widget.repoOverride ?? FuelRepo(widget.firestoreOverride ?? FirebaseFirestore.instance);
  // One line per query that failed on the last load (real error text).
  List<String> _loadErrors = const [];
  final _trucksCtl = DataTableController<VoucherTruckRow>();
  final _fillsCtl = DataTableController<FuelFill>();
  FuelUser? _user;
  FuelVoucher? _v;
  List<FuelFill> _fills = const [];
  List<VoucherTruckRow> _rows = const [];
  Map<String, FuelInterval> _intervals = const {};
  List<FuelVoucherNote> _notes = const [];
  bool _loading = true;
  // Fills filters (display + export only; totals always use every fill).
  String? _truckFilter;
  ({DateTime start, DateTime end})? _dateFilter;

  @override
  void initState() {
    super.initState();
    _load();
  }

  // Every query is guarded on its own: whatever loaded is shown, and each
  // failure becomes a line in the error row (with Retry) — never an
  // endless spinner.
  Future<void> _load() async {
    setState(() => _loading = true);
    final errors = <String>[];
    String describe(Object e) =>
        e is FirebaseException ? '${e.code}: ${e.message ?? ''}'.trim() : e is StateError ? e.message : '$e';
    Future<T?> guard<T>(String what, Future<T> Function() run) async {
      try {
        return await run();
      } catch (e) {
        errors.add('$what — ${describe(e)}');
        return null;
      }
    }

    _user ??= await guard('Permissions', () => loadFuelUser(_repo.db, widget.currentUidOverride));
    final v = await guard('Voucher', () => _repo.voucher(widget.voucherId));
    final fills = v == null ? <FuelFill>[] : (await guard('Fills', () => _repo.fillsForVoucher(v.id))) ?? <FuelFill>[];
    final notes =
        v == null ? <FuelVoucherNote>[] : (await guard('Notes', () => _repo.notesForVoucher(v.id))) ?? <FuelVoucherNote>[];
    final all = <FuelFill>[];
    for (final truck in fills.map((f) => f.vehicleId).toSet()) {
      all.addAll((await guard('Truck history ($truck)', () => _repo.fillsForTruck(truck))) ?? const <FuelFill>[]);
    }
    final byId = {for (final f in [...all, ...fills]) f.id: f};
    if (!mounted) return;
    setState(() {
      _v = v ?? _v;
      _fills = fills..sort((a, b) => b.filledAt.compareTo(a.filledAt));
      _rows = v == null ? const [] : voucherTruckBreakdown(v.id, byId.values);
      _intervals = intervalsByEndFill(byId.values);
      _notes = notes;
      _loadErrors = errors;
      _loading = false;
    });
  }

  Widget _errorRow() => Container(
        key: const ValueKey('fuel-detail-load-error'),
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
        decoration: BoxDecoration(color: AppColors.dangerBg, borderRadius: BorderRadius.circular(8)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 2),
              child: Icon(Icons.error_outline, size: 16, color: AppColors.danger),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Some data could not be loaded:\n${_loadErrors.join('\n')}',
                key: const ValueKey('fuel-detail-load-error-text'),
                style: const TextStyle(fontSize: 12, color: AppColors.danger),
              ),
            ),
            TextButton(
              key: const ValueKey('fuel-detail-retry'),
              onPressed: _loading ? null : _load,
              child: const Text('Retry'),
            ),
          ],
        ),
      );

  bool get _canAddNote => (_user?.canEnter ?? false) || (_user?.canManage ?? false);

  Future<bool> _addNote(double balance) async {
    final added = await showAddBalanceNoteDialog(context, repo: _repo, voucher: _v!, balance: balance, user: _user!);
    if (added == true) await _load();
    return added == true;
  }

  Future<void> _setStatus(String status) async {
    final u = _user!;
    String? reason;
    if (status == 'void') {
      reason = await _askReason(context, 'Void this voucher?');
      if (reason == null) return;
    }
    if (status == 'closed') {
      final balance = summarizeVoucher(_v!, _fills).balance;
      if (balance > kMoneyEpsilon && _canAddNote && mounted) {
        final choice = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            key: const ValueKey('fuel-close-note-prompt'),
            title: const Text('Close voucher', style: TextStyle(fontSize: 16)),
            content: Text('Add a note about the remaining ${formatRs(balance)}?'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
              TextButton(
                key: const ValueKey('fuel-close-skip'),
                onPressed: () => Navigator.pop(ctx, 'skip'),
                child: const Text('Skip'),
              ),
              ElevatedButton(
                key: const ValueKey('fuel-close-add-note'),
                onPressed: () => Navigator.pop(ctx, 'note'),
                child: const Text('Add note'),
              ),
            ],
          ),
        );
        if (choice == null || !mounted) return;
        if (choice == 'note') await _addNote(balance);
      }
    }
    await _repo.setVoucherStatus(_v!.id, status, reason: reason, uid: u.uid, name: u.name);
    await _load();
  }

  Future<void> _pickDates() async {
    final now = (widget.nowOverride ?? DateTime.now)().toUtc().add(kColomboOffset);
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2024),
      lastDate: DateTime(now.year, now.month, now.day),
    );
    if (picked != null) setState(() => _dateFilter = colomboDaysRange(picked.start, picked.end));
  }

  // ---------------- layout (UI only; data / actions above unchanged) ----------------
  static const double _maxContentWidth = 1100;
  static const TextStyle _num = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);
  bool _filtersOpen = false;

  List<FuelFill> get _shownFills => _fills.where((f) {
        if (_truckFilter != null && f.vehicleId != _truckFilter) return false;
        final d = _dateFilter;
        if (d != null && (f.filledAt.isBefore(d.start) || !f.filledAt.isBefore(d.end))) return false;
        return true;
      }).toList();

  String get _dateText => _dateFilter == null
      ? 'All dates'
      : '${colomboYmd(_dateFilter!.start)} – ${colomboYmd(_dateFilter!.end.subtract(const Duration(seconds: 1)))}';

  Map<String, String> get _truckNames => {for (final f in _fills) f.vehicleId: f.vehicleNumber};

  // Export: the on-screen table (keeps its sort) when it is attached,
  // otherwise (phone card list / other tab) the same columns from the rows.
  Future<void> _export(String which, String format) async {
    final v = _v;
    if (v == null) return;
    final s = summarizeVoucher(v, _fills);
    final trucks = _truckNames;
    if (which == 'fills') {
      final header = ['Station: ${v.station}'];
      final filters = fuelVoucherFillExportFilters(
        truck: _truckFilter == null ? null : trucks[_truckFilter],
        dates: _dateFilter == null ? null : _dateText,
      );
      if (_fillsCtl.isAttached) {
        await exportDataTable<FuelFill>(context,
            format: format,
            controller: _fillsCtl,
            title: 'Fuel voucher ${v.voucherNo} — fills',
            db: widget.firestoreOverride,
            uid: widget.currentUidOverride,
            extraHeaderLines: header,
            filters: filters);
      } else {
        await _exportRows<FuelFill>(format, 'Fuel voucher ${v.voucherNo} — fills',
            fuelVoucherDetailFillColumns(_intervals, db: _repo.db), _shownFills, header, filters);
      }
    } else {
      final header = [
        'Station: ${v.station}',
        'Total ${formatRs(s.total)} · used ${formatRs(s.used)} · balance ${formatRs(s.balance)}',
      ];
      if (_trucksCtl.isAttached) {
        await exportDataTable<VoucherTruckRow>(context,
            format: format,
            controller: _trucksCtl,
            title: 'Fuel voucher ${v.voucherNo} — trucks',
            db: widget.firestoreOverride,
            uid: widget.currentUidOverride,
            extraHeaderLines: header);
      } else {
        await _exportRows<VoucherTruckRow>(
            format, 'Fuel voucher ${v.voucherNo} — trucks', fuelVoucherTruckColumns(), _rows, header, const []);
      }
    }
  }

  Future<void> _exportRows<T>(String format, String title, List<DataTableColumn<T>> columns, List<T> rows,
      List<String> header, List<String> filters) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final by = await currentUserExportLabel(db: widget.firestoreOverride, uid: widget.currentUidOverride);
      final e = buildTableExport<T>(
        title: title,
        columns: columns,
        rows: rows,
        generatedBy: by,
        filters: filters,
        now: colomboWallClock(DateTime.now()),
        timeZoneLabel: kDailyCheckTimezone,
        extraHeaderLines: header,
      );
      format == DataTableToolbar.exportPng ? await exportTablePng(e) : await exportTablePdf(e);
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('Export failed: $e')));
    }
  }

  // Rebuilt when the users directory changes, so a renamed person shows
  // their new name in the header, the fills table and the notes at once.
  @override
  Widget build(BuildContext context) => UserDirectoryBuilder(db: _repo.db, builder: _build);

  Widget _build(BuildContext context) {
    final v = _v;
    final s = v == null ? null : summarizeVoucher(v, _fills);
    final now = (widget.nowOverride ?? DateTime.now)();
    return Scaffold(
      appBar: AppBar(
        title: Text(v == null ? 'Voucher' : 'Voucher ${v.voucherNo}'),
        actions: [
          if (v != null && v.isActive && ((_user?.canManage ?? false) || (_user?.canVoid ?? false)))
            PopupMenuButton<String>(
              key: const ValueKey('fuel-voucher-menu'),
              tooltip: 'Close / void',
              onSelected: _setStatus,
              itemBuilder: (_) => [
                if (_user!.canManage)
                  const PopupMenuItem(
                      key: ValueKey('fuel-voucher-close'), value: 'closed', child: Text('Close voucher')),
                if (_user!.canVoid)
                  const PopupMenuItem(
                      key: ValueKey('fuel-voucher-void'), value: 'void', child: Text('Void voucher')),
              ],
            ),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxContentWidth),
          child: _loading && v == null && _loadErrors.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : LayoutBuilder(builder: (context, box) {
                  // Short window: the whole page scrolls (header scrolls
                  // away, collapsed) and the tab content keeps a normal
                  // minimum height instead of a squeezed / broken table.
                  final short = v != null && box.maxHeight.isFinite && box.maxHeight < kFuelDetailShortHeight;
                  final error = _loadErrors.isEmpty
                      ? null
                      : Padding(padding: const EdgeInsets.fromLTRB(12, 8, 12, 0), child: _errorRow());
                  if (short) {
                    return SingleChildScrollView(
                      key: const ValueKey('fuel-detail-short-scroll'),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ?error,
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                            child: _header(v, s!, now, compact: true),
                          ),
                          _tabBar(),
                          if (_loading) const LinearProgressIndicator(minHeight: 2),
                          SizedBox(
                            height: math.max(kFuelDetailMinTabHeight, box.maxHeight - 44),
                            child: _tabContent(s),
                          ),
                        ],
                      ),
                    );
                  }
                  return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ?error,
                    if (v == null)
                      if (_loadErrors.isEmpty)
                        const Expanded(child: Center(child: Text('Voucher not found.')))
                      else
                        const SizedBox.shrink()
                    else ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                        child: _header(v, s!, now),
                      ),
                      _tabBar(),
                      if (_loading) const LinearProgressIndicator(minHeight: 2),
                      Expanded(child: _tabContent(s)),
                    ],
                  ],
                  );
                }),
        ),
      ),
    );
  }

  Widget _tabBar() => TabBar(
        controller: _tabs,
        labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        unselectedLabelStyle: const TextStyle(fontSize: 13),
        tabs: [
          const Tab(key: ValueKey('fuel-detail-tab-fills'), height: 36, text: 'Fills'),
          const Tab(key: ValueKey('fuel-detail-tab-trucks'), height: 36, text: 'Trucks'),
          Tab(key: const ValueKey('fuel-detail-tab-notes'), height: 36, text: 'Notes (${_notes.length})'),
        ],
      );

  Widget _tabContent(VoucherSummary s) => AnimatedSwitcher(
        duration: fuelDur(context, 220),
        switchInCurve: kFuelCurve,
        child: KeyedSubtree(
          key: ValueKey('fuel-detail-tab-body-${_tabs.index}'),
          child: switch (_tabs.index) {
            0 => _fillsTab(),
            1 => _trucksTab(),
            _ => _notesTab(s),
          },
        ),
      );

  // ---- header card ----
  // [compact] (short windows): stat tiles + muted info collapse into one line.
  Widget _header(FuelVoucher v, VoucherSummary s, DateTime now, {bool compact = false}) {
    final barColor = s.exhausted ? AppColors.danger : s.low ? AppColors.warning : AppColors.success;
    final (statusLabel, statusColor) = switch (v.status) {
      'void' => ('Void', AppColors.danger),
      'closed' => ('Closed', AppColors.textSecondary),
      _ => ('Active', AppColors.success),
    };
    final avgPpl = s.litres <= 0 ? null : s.used / s.litres;
    final meta = [
      if (v.issuedDate != null) 'Issued ${colomboYmd(v.issuedDate!)}',
      if (v.expiryDate != null) 'Expires ${colomboYmd(v.expiryDate!)}',
      if (v.createdByName.isNotEmpty || v.createdByUid.isNotEmpty)
        'by ${displayNameFor(v.createdByUid, v.createdByName, db: _repo.db, fallback: '')}',
      if (v.note.isNotEmpty) v.note,
    ].join(' · ');
    final canNote = s.balance > kMoneyEpsilon && _canAddNote && v.status != 'void';
    return Container(
      key: const ValueKey('fuel-detail-header'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(v.voucherNo, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                        overflow: TextOverflow.ellipsis),
                    Text(v.station, style: _small, overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    FuelChip(statusLabel, statusColor, key: const ValueKey('fuel-detail-status')),
                    AnimatedSwitcher(
                      duration: fuelDur(context, 250),
                      child: s.exhausted
                          ? const FuelChip('Exhausted', AppColors.danger, key: ValueKey('fuel-detail-exhausted'))
                          : s.low
                              ? const FuelChip('Low', AppColors.warning, key: ValueKey('fuel-detail-low'))
                              : const SizedBox.shrink(),
                    ),
                    FuelChip('Notes (${_notes.length})', AppColors.info, key: const ValueKey('fuel-notes-chip')),
                    if (balanceNoteMissing(v, s, _notes.length))
                      const FuelChip('Balance note missing', AppColors.warning,
                          key: ValueKey('fuel-detail-note-missing')),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FuelBalanceBar(ratio: s.usedRatio, color: barColor),
                    const SizedBox(height: 4),
                    Text('${formatRs(s.used)} used / ${formatRs(s.total)}',
                        key: const ValueKey('fuel-detail-used'),
                        style: _small.merge(_num),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  const Text('left', style: _small),
                  FuelCountUp(
                    key: ValueKey('fuel-voucher-balance-${v.id}'),
                    value: s.balance,
                    format: formatRs,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: barColor,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (compact) ...[
            const SizedBox(height: 6),
            Text(
              '${s.litres.toStringAsFixed(1)} L · ${s.fills} fills · ${s.trucks} trucks · '
              '${avgPpl == null ? '-' : avgPpl.toStringAsFixed(2)} Rs/L',
              key: const ValueKey('fuel-detail-stats-compact'),
              style: _small.merge(_num),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ] else ...[
          const SizedBox(height: 10),
          LayoutBuilder(builder: (context, c) {
            final perRow = c.maxWidth < 520 ? 2 : 4;
            final w = (c.maxWidth - (perRow - 1) * 8) / perRow;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (k, label, value) in [
                  ('litres', 'Litres', s.litres.toStringAsFixed(1)),
                  ('fills', 'Fills', '${s.fills}'),
                  ('trucks', 'Trucks', '${s.trucks}'),
                  ('ppl', 'Avg Rs/L', avgPpl == null ? '-' : avgPpl.toStringAsFixed(2)),
                ])
                  Container(
                    key: ValueKey('fuel-detail-stat-$k'),
                    width: w,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    decoration: BoxDecoration(color: AppColors.background, borderRadius: BorderRadius.circular(8)),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(label, style: _small),
                        Text(value,
                            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700).merge(_num),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                      ],
                    ),
                  ),
              ],
            );
          }),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(meta, key: const ValueKey('fuel-detail-meta'), style: _small, maxLines: 2, overflow: TextOverflow.ellipsis),
          ],
          ],
          const SizedBox(height: 4),
          Wrap(
            key: const ValueKey('fuel-detail-actions'),
            spacing: 4,
            runSpacing: 0,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (canNote)
                TextButton.icon(
                  key: const ValueKey('fuel-add-note'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _addNote(s.balance),
                  icon: const Icon(Icons.note_add_outlined, size: 16),
                  label: Text('Add balance note (${formatRs(s.balance)} left)', style: const TextStyle(fontSize: 12.5)),
                ),
              PopupMenuButton<String>(
                key: const ValueKey('fuel-detail-export'),
                tooltip: 'Export',
                onSelected: (k) {
                  final parts = k.split(':');
                  _export(parts[0], parts[1]);
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(
                      key: ValueKey('fuel-detail-export-fills-pdf'), value: 'fills:pdf', child: Text('Fills — PDF')),
                  PopupMenuItem(
                      key: ValueKey('fuel-detail-export-fills-png'), value: 'fills:png', child: Text('Fills — Image (PNG)')),
                  PopupMenuItem(
                      key: ValueKey('fuel-detail-export-trucks-pdf'), value: 'trucks:pdf', child: Text('Trucks — PDF')),
                  PopupMenuItem(
                      key: ValueKey('fuel-detail-export-trucks-png'),
                      value: 'trucks:png',
                      child: Text('Trucks — Image (PNG)')),
                ],
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.ios_share, size: 16, color: AppColors.primary),
                    SizedBox(width: 6),
                    Text('Export', style: TextStyle(fontSize: 12.5, color: AppColors.primary)),
                  ]),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---- Fills tab ----
  Widget _filterControls(Map<String, String> trucks) => Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String?>(
            key: const ValueKey('fuel-detail-truck-filter'),
            value: _truckFilter,
            isDense: true,
            style: const TextStyle(fontSize: 12.5, color: AppColors.textPrimary),
            items: [
              const DropdownMenuItem<String?>(value: null, child: Text('All trucks')),
              for (final e in trucks.entries) DropdownMenuItem<String?>(value: e.key, child: Text(e.value)),
            ],
            onChanged: (t) => setState(() => _truckFilter = t),
          ),
          TextButton.icon(
            key: const ValueKey('fuel-detail-date-filter'),
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: _pickDates,
            icon: const Icon(Icons.date_range, size: 16),
            label: Text(_dateText, style: const TextStyle(fontSize: 12.5)),
          ),
          if (_dateFilter != null || _truckFilter != null)
            TextButton(
              key: const ValueKey('fuel-detail-clear-filters'),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () => setState(() {
                _dateFilter = null;
                _truckFilter = null;
              }),
              child: const Text('Clear', style: TextStyle(fontSize: 12.5)),
            ),
        ],
      );

  Widget _fillsTab() {
    final shown = _shownFills;
    final trucks = _truckNames;
    final phone = MediaQuery.sizeOf(context).width < 600;
    final active = (_truckFilter != null ? 1 : 0) + (_dateFilter != null ? 1 : 0);
    final count = Text('${shown.length} of ${_fills.length} fills',
        key: const ValueKey('fuel-detail-fill-count'), style: _small);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
          child: phone
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(children: [
                      TextButton.icon(
                        key: const ValueKey('fuel-detail-filters-toggle'),
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () => setState(() => _filtersOpen = !_filtersOpen),
                        icon: const Icon(Icons.filter_list, size: 16),
                        label: Text(active == 0 ? 'Filters' : 'Filters ($active)', style: const TextStyle(fontSize: 12.5)),
                      ),
                      const Spacer(),
                      count,
                    ]),
                    AnimatedSize(
                      duration: fuelDur(context, 220),
                      curve: kFuelCurve,
                      alignment: Alignment.topCenter,
                      child: _filtersOpen ? _filterControls(trucks) : const SizedBox(width: double.infinity),
                    ),
                  ],
                )
              : Row(children: [Expanded(child: _filterControls(trucks)), count]),
        ),
        Expanded(
          child: shown.isEmpty
              ? _empty(Icons.local_gas_station_outlined,
                  _fills.isEmpty ? 'No fills yet.' : 'No fills for these filters.')
              : phone
                  ? _fillCards(shown)
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                      child: DataTableView<FuelFill>(
                        key: const ValueKey('fuel-voucher-fills'),
                        columns: fuelVoucherDetailFillColumns(_intervals, db: _repo.db),
                        rows: shown,
                        controller: _fillsCtl,
                        rowKey: (f) => f.id,
                        rowHeight: 40,
                        headerHeight: 36,
                        resetPageKey: '$_truckFilter|$_dateText',
                        onRowTap: (f) =>
                            showFuelFillSheet(context, fill: f, repo: _repo, user: _user!, onChanged: _load),
                        emptyState: _empty(Icons.local_gas_station_outlined, 'No fills for these filters.'),
                      ),
                    ),
        ),
      ],
    );
  }

  Widget _fillCards(List<FuelFill> fills) => ListView.separated(
        key: const ValueKey('fuel-voucher-fill-cards'),
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
        itemCount: fills.length,
        separatorBuilder: (_, _) => const SizedBox(height: 6),
        itemBuilder: (context, i) {
          final f = fills[i];
          final iv = _intervals[f.id];
          final faded = f.isVoid ? AppColors.textMuted : AppColors.textPrimary;
          return FuelAppear(
            index: i,
            child: Material(
              color: AppColors.card,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: const BorderSide(color: AppColors.border),
              ),
              child: InkWell(
                key: ValueKey('fuel-fill-card-${f.id}'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => showFuelFillSheet(context, fill: f, repo: _repo, user: _user!, onChanged: _load),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${colomboYmdHm(f.filledAt)} · ${f.vehicleNumber}',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: faded,
                                  decoration: f.isVoid ? TextDecoration.lineThrough : null,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            const SizedBox(height: 2),
                            Text(
                              '${f.litres.toStringAsFixed(1)} L · ${formatRs(f.amount)} · '
                              '${f.isVoid ? '-' : formatKmPerL(iv?.kmPerL)} km/L',
                              style: _small.merge(_num),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (f.isVoid && f.voidReason.isNotEmpty)
                              Text('Void: ${f.voidReason}',
                                  style: const TextStyle(fontSize: 11.5, color: AppColors.danger),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (f.note.isNotEmpty)
                        const Padding(
                          padding: EdgeInsets.only(right: 4),
                          child: Icon(Icons.notes, size: 16, color: AppColors.textSecondary),
                        ),
                      if (!f.isVoid && iv != null && iv.needsCheck) ...[
                        FuelCheckChip(iv.checkReasons),
                        const SizedBox(width: 4),
                      ],
                      if (f.isVoid) FuelChip('Void', AppColors.danger, key: ValueKey('fuel-void-chip-${f.id}')),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );

  // ---- Trucks tab ----
  Widget _trucksTab() => _rows.isEmpty
      ? _empty(Icons.local_shipping_outlined, 'No fills yet.')
      : Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          child: DataTableView<VoucherTruckRow>(
            key: const ValueKey('fuel-voucher-trucks'),
            columns: fuelVoucherTruckColumns(),
            rows: _rows,
            controller: _trucksCtl,
            rowKey: (r) => r.vehicleId,
            rowHeight: 40,
            headerHeight: 36,
            onRowTap: (r) => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => TruckFuelHistoryScreen(
                vehicleId: r.vehicleId,
                vehicleNumber: r.vehicleNumber,
                firestoreOverride: widget.firestoreOverride,
              ),
            )),
            emptyState: _empty(Icons.local_shipping_outlined, 'No fills yet.'),
          ),
        );

  // ---- Notes tab ----
  Widget _notesTab(VoucherSummary s) {
    final v = _v!;
    final canNote = s.balance > kMoneyEpsilon && _canAddNote && v.status != 'void';
    return ListView(
      key: const ValueKey('fuel-detail-notes'),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      children: [
        Row(children: [
          const Expanded(child: Text('BALANCE NOTES', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.textSecondary))),
          if (canNote)
            TextButton.icon(
              key: const ValueKey('fuel-notes-tab-add'),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () => _addNote(s.balance),
              icon: const Icon(Icons.note_add_outlined, size: 16),
              label: const Text('Add balance note', style: TextStyle(fontSize: 12.5)),
            ),
        ]),
        if (_notes.isEmpty)
          SizedBox(height: 160, child: _empty(Icons.sticky_note_2_outlined, 'No balance notes yet.', key: 'fuel-notes-empty'))
        else
          for (var i = 0; i < _notes.length; i++) FuelAppear(index: i, child: _noteTile(_notes[i])),
      ],
    );
  }

  Widget _empty(IconData icon, String text, {String? key}) => Center(
        key: key == null ? null : ValueKey(key),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 28, color: AppColors.textMuted),
            const SizedBox(height: 6),
            Text(text, style: _small),
          ],
        ),
      );

  // Read-only (append-only collection — no edit / delete).
  Widget _noteTile(FuelVoucherNote n) => Container(
        key: ValueKey('fuel-note-${n.id}'),
        margin: const EdgeInsets.only(top: 4),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: AppColors.background,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(n.text, style: const TextStyle(fontSize: 12.5)),
            const SizedBox(height: 2),
            Text(
              [
                if (n.category != null) n.category!,
                if (n.amount != null) formatRs(n.amount!),
                'balance then ${formatRs(n.balanceAtNote)}',
                '${displayNameFor(n.createdByUid, n.createdByName, db: _repo.db, fallback: '')}'
                    '${n.createdAt == null ? '' : ' · ${colomboYmdHm(n.createdAt!)}'}',
              ].join(' · '),
              style: _small,
            ),
          ],
        ),
      );
}

// Voucher-detail fills columns: key columns first (Date, Truck, Litres, Rs,
// km/L, Status), then the rest — the SAME column set as fuelFillColumns
// (table + export), numbers in tabular figures.
const List<String> kVoucherDetailFillColumnOrder = [
  'Date', 'Truck', 'Litres', 'Rs', 'km/L', 'Status',
  'Rs/L', 'Km', 'Km src', 'Full', 'Entered by', 'Note', 'Void reason', 'Voucher',
];

// [db]: whose users directory resolves "Entered by" to the current name.
List<DataTableColumn<FuelFill>> fuelVoucherDetailFillColumns(Map<String, FuelInterval> intervals,
    {FirebaseFirestore? db}) {
  final all = fuelFillColumns(intervals: intervals, db: db);
  int rank(DataTableColumn<FuelFill> c) {
    final i = kVoucherDetailFillColumnOrder.indexOf(c.label);
    return i < 0 ? kVoucherDetailFillColumnOrder.length : i;
  }
  final sorted = [...all]..sort((a, b) => rank(a).compareTo(rank(b)));
  return [
    for (final c in sorted)
      DataTableColumn<FuelFill>(
        label: c.label,
        width: c.width,
        numeric: c.numeric,
        isDate: c.isDate,
        compare: c.compare,
        exportValue: c.exportValue,
        cellBuilder: (ctx, f) => DefaultTextStyle.merge(
          style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
          child: c.cellBuilder(ctx, f),
        ),
      ),
  ];
}

// Voucher detail body height below which the page scrolls as a whole
// (collapsed header) and the tab content keeps at least this height.
const double kFuelDetailShortHeight = 600;
const double kFuelDetailMinTabHeight = 320;

List<String> fuelVoucherFillExportFilters({String? truck, String? dates}) => [
      'Truck: ${truck ?? 'All'}',
      'Dates: ${dates ?? 'All'}',
    ];

// "What happened to the remaining money?" — append-only note. FUEL_ENTER or
// FUEL_MANAGE (admin / owner always). Client id fixed per dialog.
Future<bool?> showAddBalanceNoteDialog(BuildContext context,
    {required FuelRepo repo, required FuelVoucher voucher, required double balance, required FuelUser user}) {
  final noteId = repo.notesRef.doc().id;
  final text = TextEditingController();
  final amount = TextEditingController();
  String? category;
  String? error;
  var saving = false;
  return showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setD) => AlertDialog(
        title: Text('Balance note — ${formatRs(balance)} left', style: const TextStyle(fontSize: 15)),
        content: SizedBox(
          width: 380,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const ValueKey('fuel-note-text'),
                  controller: text,
                  maxLines: 3,
                  minLines: 1,
                  decoration: const InputDecoration(
                    labelText: 'What happened to the remaining money?',
                    isDense: true,
                  ),
                ),
                TextField(
                  key: const ValueKey('fuel-note-amount'),
                  controller: amount,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'Amount (Rs, optional)', isDense: true),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (var i = 0; i < kBalanceNoteCategories.length; i++)
                      ChoiceChip(
                        key: ValueKey('fuel-note-cat-$i'),
                        visualDensity: VisualDensity.compact,
                        label: Text(kBalanceNoteCategories[i], style: const TextStyle(fontSize: 12)),
                        selected: category == kBalanceNoteCategories[i],
                        onSelected: (on) => setD(() => category = on ? kBalanceNoteCategories[i] : null),
                      ),
                  ],
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(error!,
                        key: const ValueKey('fuel-note-error'),
                        style: const TextStyle(color: AppColors.danger, fontSize: 12)),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            key: const ValueKey('fuel-note-save'),
            onPressed: saving
                ? null
                : () async {
                    final amt = amount.text.trim().isEmpty ? null : double.tryParse(amount.text.trim());
                    if (amount.text.trim().isNotEmpty && amt == null) {
                      setD(() => error = 'Amount must be a number (or leave it empty).');
                      return;
                    }
                    final err = validateBalanceNote(text: text.text, amount: amt, balance: balance);
                    if (err != null) {
                      setD(() => error = err);
                      return;
                    }
                    setD(() {
                      saving = true;
                      error = null;
                    });
                    try {
                      await repo.addVoucherNote(
                        noteId: noteId,
                        voucher: voucher,
                        text: text.text,
                        amount: amt,
                        category: category,
                        uid: user.uid,
                        name: user.name,
                      );
                      if (ctx.mounted) Navigator.pop(ctx, true);
                    } catch (e) {
                      setD(() {
                        saving = false;
                        error = e is StateError ? e.message : 'Not saved: ${e is FirebaseException ? e.code : e}';
                      });
                    }
                  },
            child: const Text('SAVE NOTE'),
          ),
        ],
      ),
    ),
  );
}

List<DataTableColumn<VoucherTruckRow>> fuelVoucherTruckColumns() {
  DataTableColumn<VoucherTruckRow> t(String label, double w, String Function(VoucherTruckRow) v,
          {int Function(VoucherTruckRow, VoucherTruckRow)? cmp, bool num = false}) =>
      DataTableColumn<VoucherTruckRow>(
        label: label,
        width: w,
        numeric: num,
        cellBuilder: (_, r) => Text(v(r), overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
        compare: cmp ?? (a, b) => v(a).compareTo(v(b)),
        exportValue: v,
      );
  return [
    t('Truck', 100, (r) => r.vehicleNumber),
    t('Fills', 50, (r) => '${r.fills}', cmp: (a, b) => a.fills.compareTo(b.fills), num: true),
    t('Litres', 70, (r) => r.litres.toStringAsFixed(1), cmp: (a, b) => a.litres.compareTo(b.litres), num: true),
    t('Rs', 100, (r) => formatRs(r.amount), cmp: (a, b) => a.amount.compareTo(b.amount), num: true),
    t('Km driven', 90, (r) => '${formatKm(r.kmDriven)}${r.hasBaselineBeforeVoucher ? '' : '*'}',
        cmp: (a, b) => (a.kmDriven ?? 0).compareTo(b.kmDriven ?? 0), num: true),
    t('km/L', 60, (r) => formatKmPerL(r.kmPerL), num: true),
    DataTableColumn<VoucherTruckRow>(
      label: 'Check',
      width: 64,
      cellBuilder: (_, r) => r.needsCheck ? const FuelCheckChip(['see truck history']) : const Text('-'),
      exportValue: (r) => r.needsCheck ? 'Check' : '-',
    ),
  ];
}

// ---------------- truck history ----------------
class TruckFuelHistoryScreen extends StatefulWidget {
  final String vehicleId;
  final String vehicleNumber;
  final FirebaseFirestore? firestoreOverride;
  const TruckFuelHistoryScreen({super.key, required this.vehicleId, required this.vehicleNumber, this.firestoreOverride});
  @override
  State<TruckFuelHistoryScreen> createState() => _TruckFuelHistoryScreenState();
}

class _TruckFuelHistoryScreenState extends State<TruckFuelHistoryScreen> {
  late final FuelRepo _repo = FuelRepo(widget.firestoreOverride ?? FirebaseFirestore.instance);
  List<FuelFill>? _fills;

  @override
  void initState() {
    super.initState();
    _repo.fillsForTruck(widget.vehicleId).then((f) {
      if (mounted) setState(() => _fills = f);
    });
  }

  @override
  Widget build(BuildContext context) {
    final fills = _fills;
    final intervals = fills == null ? const <FuelInterval>[] : fuelIntervals(fills);
    final byTo = {for (final i in intervals) i.to.id: i};
    final sorted = fills == null ? const <FuelFill>[] : ([...fills]..sort((a, b) => b.filledAt.compareTo(a.filledAt)));
    final spark = [for (final i in intervals) if (i.kmPerL != null) i.kmPerL!];
    return Scaffold(
      appBar: AppBar(title: Text('Fuel — ${widget.vehicleNumber}')),
      body: fills == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(10),
              children: [
                Text('km/L (full to full): ${formatKmPerL(averageKmPerL(intervals))} avg', style: _title),
                if (spark.length >= 2) FuelSparkline(spark, key: const ValueKey('fuel-sparkline')),
                const SizedBox(height: 6),
                for (var n = 0; n < sorted.length; n++)
                  FuelAppear(
                    index: n,
                    child: _historyRow(sorted[n], byTo[sorted[n].id], fills),
                  ),
              ],
            ),
    );
  }

  Widget _historyRow(FuelFill f, FuelInterval? i, List<FuelFill> all) {
    final note = fillBaselineNote(f, all);
    return Container(
      key: ValueKey('fuel-history-${f.id}'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.border))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text(
                '${colomboYmdHm(f.filledAt)} · ${f.litres.toStringAsFixed(1)} L · ${formatRs(f.amount)}',
                style: TextStyle(fontSize: 12.5, decoration: f.isVoid ? TextDecoration.lineThrough : null),
              ),
            ),
            if (!f.fullTank) const FuelChip('partial', AppColors.textSecondary),
            if (note != null) FuelChip(note, AppColors.info, key: const ValueKey('fuel-first-fill')),
            if (i != null && i.needsCheck) FuelCheckChip(i.checkReasons),
          ]),
          Text(
            '${formatKm(f.kmAtFill)} (${f.kmSource}${f.kmStale ? ', stale' : ''})'
            '${i == null ? '' : ' · ${formatKm(i.km)} · ${formatKmPerL(i.kmPerL)} km/L · '
                '${i.lPer100km == null ? '-' : i.lPer100km!.toStringAsFixed(1)} L/100km · '
                '${i.rsPerKm == null ? '-' : i.rsPerKm!.toStringAsFixed(2)} Rs/km'}',
            style: _small,
          ),
        ],
      ),
    );
  }
}

// Entry tile / action for dashboards and the supervisor Fuel screen. Hidden
// unless the signed-in user has FUEL_VIEW.
class FuelVouchersEntry extends StatefulWidget {
  final Widget Function(BuildContext context, VoidCallback open) builder;
  const FuelVouchersEntry({super.key, required this.builder});
  @override
  State<FuelVouchersEntry> createState() => _FuelVouchersEntryState();
}

class _FuelVouchersEntryState extends State<FuelVouchersEntry> {
  bool _show = false;
  @override
  void initState() {
    super.initState();
    loadFuelUser(FirebaseFirestore.instance, null).then((u) {
      if (mounted && u.canView) setState(() => _show = true);
    });
  }

  @override
  Widget build(BuildContext context) => _show
      ? widget.builder(context, () => pushWebAware(context, const FuelVouchersScreen()))
      : const SizedBox.shrink();
}


// ---------------- shared with the old Fuel Entry (main.dart) ----------------
Future<({List<FuelVoucher> vouchers, Map<String, VoucherSummary> sums})> loadActiveVouchersWithSummaries(
    FuelRepo repo) async {
  final vouchers = await repo.activeVouchers();
  final fills = vouchers.isEmpty ? <FuelFill>[] : await repo.fillsForVouchers(vouchers.map((v) => v.id));
  return (vouchers: vouchers, sums: {for (final v in vouchers) v.id: summarizeVoucher(v, fills)});
}

Future<QueryDocumentSnapshot<Map<String, dynamic>>?> showFuelTruckPicker(
        BuildContext context, List<QueryDocumentSnapshot<Map<String, dynamic>>> trucks) =>
    showModalBottomSheet<QueryDocumentSnapshot<Map<String, dynamic>>>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _TruckPickerSheet(trucks: trucks),
    );

// Company trucks first, then by number.
Future<List<QueryDocumentSnapshot<Map<String, dynamic>>>> loadFuelTrucks(FirebaseFirestore db) async {
  final docs = (await db.collection('trucks').get()).docs;
  docs.sort((a, b) {
    final ac = a.data()['isCompanyTruck'] == true ? 0 : 1;
    final bc = b.data()['isCompanyTruck'] == true ? 0 : 1;
    if (ac != bc) return ac.compareTo(bc);
    return (a.data()['truckNumber'] ?? '').toString().compareTo((b.data()['truckNumber'] ?? '').toString());
  });
  return docs;
}

// "No voucher" + one compact chip per active voucher (number, station,
// balance, Low / Exhausted).
class FuelVoucherChoiceChips extends StatelessWidget {
  final List<FuelVoucher> vouchers;
  final Map<String, VoucherSummary> sums;
  final String? selectedId;
  final ValueChanged<String?> onSelected;
  final String keyPrefix;
  const FuelVoucherChoiceChips({
    super.key,
    required this.vouchers,
    required this.sums,
    required this.selectedId,
    required this.onSelected,
    this.keyPrefix = 'fuel-entry-voucher',
  });

  @override
  Widget build(BuildContext context) {
    final maxW = math.max(120.0, MediaQuery.sizeOf(context).width - 110);
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        ChoiceChip(
          key: ValueKey('$keyPrefix-none'),
          visualDensity: VisualDensity.compact,
          selected: selectedId == null,
          label: const Text('No voucher', style: TextStyle(fontSize: 12)),
          onSelected: (_) => onSelected(null),
        ),
        for (final v in vouchers)
          ChoiceChip(
            key: ValueKey('$keyPrefix-${v.id}'),
            visualDensity: VisualDensity.compact,
            selected: selectedId == v.id,
            onSelected: (_) => onSelected(v.id),
            label: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text('${v.voucherNo} · ${v.station} · ${formatRs(sums[v.id]?.balance ?? 0)}',
                        style: const TextStyle(fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  if (sums[v.id] != null && (sums[v.id]!.low || sums[v.id]!.exhausted)) ...[
                    const SizedBox(width: 4),
                    FuelChip(
                      sums[v.id]!.exhausted ? 'Exhausted' : 'Low',
                      sums[v.id]!.exhausted ? AppColors.danger : AppColors.warning,
                      key: ValueKey('$keyPrefix-low-${v.id}'),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

// Old Fuel Entry -> fuel_fills link. Writes the fill (idempotent on
// [fillId]) with fuelEntryId, then fuelFillId / fuelVoucherId /
// fuelVoucherNo back on the fuel_entries doc and clears any earlier failure.
Future<void> linkFuelFillToEntry({
  required FuelRepo repo,
  required DocumentReference<Map<String, dynamic>> entryRef,
  required String fillId,
  required FuelVoucher voucher,
  required String vehicleId,
  required Map<String, dynamic> truck,
  required double litres,
  required double amount,
  required bool fullTank,
  required double? kmAtFill,
  required String kmSource,
  required bool kmStale,
  required DateTime filledAt,
  required String uid,
  required String name,
  String note = '',
}) async {
  await repo.recordFill(
    fillId: fillId,
    voucher: voucher,
    truck: truck,
    vehicleId: vehicleId,
    litres: litres,
    amount: amount,
    fullTank: fullTank,
    kmAtFill: kmAtFill,
    kmSource: kmSource,
    kmStale: kmStale,
    filledAt: filledAt,
    uid: uid,
    name: name,
    note: note,
    extra: {'fuelEntryId': entryRef.id},
  );
  await entryRef.update({
    'fuelFillId': fillId,
    'fuelVoucherId': voucher.id,
    'fuelVoucherNo': voucher.voucherNo,
    'fuelFillSyncError': FieldValue.delete(),
    'fuelFillPending': FieldValue.delete(),
  });
}

// Admin / owner retry from Fuel Reports for an entry flagged
// fuelFillSyncError: rebuilds the fill from the saved fuelFillPending.
// enteredByUid is the retrying admin (the fuel_fills create rule requires
// enteredByUid == auth uid); the original enterer is kept in the name.
Future<void> retryLinkedFuelFill({
  required FirebaseFirestore db,
  required DocumentReference<Map<String, dynamic>> entryRef,
  required Map<String, dynamic> entry,
  required String uid,
  required String name,
}) async {
  final p = entry['fuelFillPending'];
  if (p is! Map) throw StateError('No saved voucher details on this entry.');
  final repo = FuelRepo(db);
  final voucher = await repo.voucher((p['voucherId'] ?? '').toString());
  if (voucher == null) throw StateError('Voucher not found.');
  final truckId = (p['vehicleId'] ?? '').toString();
  final truck = (await db.collection('trucks').doc(truckId).get()).data() ??
      {'truckNumber': (entry['truckNumber'] ?? '').toString()};
  final filledAt = p['filledAt'];
  await linkFuelFillToEntry(
    repo: repo,
    entryRef: entryRef,
    fillId: (entry['fuelFillId'] ?? p['fillId'] ?? repo.fillsRef.doc().id).toString(),
    voucher: voucher,
    vehicleId: truckId,
    truck: truck,
    litres: (p['litres'] as num).toDouble(),
    amount: (p['amount'] as num).toDouble(),
    fullTank: p['fullTank'] != false,
    kmAtFill: (p['kmAtFill'] as num?)?.toDouble(),
    kmSource: (p['kmSource'] ?? 'manual').toString(),
    kmStale: p['kmStale'] == true,
    filledAt: filledAt is Timestamp ? filledAt.toDate() : DateTime.now(),
    uid: uid,
    name: '${p['enteredByName'] ?? ''} (retried by $name)',
    note: (p['note'] ?? '').toString(),
  );
}
