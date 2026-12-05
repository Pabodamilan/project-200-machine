// GARAGE UI — presentation only (no queries, no calculations of its own):
// the animated hero (CustomPainter truck scene + fleet health ring), the
// truck cards, and the per-truck quick actions / tab selector / sections.
// Data comes from what the Garage screen already loads: the company-truck
// list, the shared ServiceAlertsCache result and the cached
// vehicle_km_cache bulk read. Colours / motion: GarageTokens (app_theme).
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_theme.dart';
import 'main.dart'
    show
        ServiceAlert,
        ServiceAlertKind,
        ServiceAlertSeverity,
        TruckOwnership,
        truckOwnershipLabel,
        buildTechnicalServiceRows;
import 'vehicle_meter_logic.dart' show ClusterMotion, clusterMotionLabel;
import 'vehicle_meter_widgets.dart' show OdometerDigits;

// ---------------- fleet health (pure) ----------------

// One truck's health from its worst alert (buildTechnicalServiceRows —
// the Technical home card's own ranking).
GarageHealth garageHealthOf(ServiceAlert? a) {
  if (a == null) return GarageHealth.ok;
  if (a.kind == ServiceAlertKind.serviceAwaitingApproval) {
    return GarageHealth.awaiting;
  }
  switch (a.severity) {
    case ServiceAlertSeverity.overdue:
    case ServiceAlertSeverity.missed:
      return GarageHealth.overdue;
    case ServiceAlertSeverity.dueSoon:
      return GarageHealth.dueSoon;
    case ServiceAlertSeverity.kmUnknown:
      return GarageHealth.unknown;
    default:
      return GarageHealth.ok;
  }
}

class GarageFleetCounts {
  final int ok, dueSoon, overdue, awaiting, unknown;
  const GarageFleetCounts({
    this.ok = 0,
    this.dueSoon = 0,
    this.overdue = 0,
    this.awaiting = 0,
    this.unknown = 0,
  });

  int get total => ok + dueSoon + overdue + awaiting + unknown;
  int of(GarageHealth h) => switch (h) {
    GarageHealth.ok => ok,
    GarageHealth.dueSoon => dueSoon,
    GarageHealth.overdue => overdue,
    GarageHealth.awaiting => awaiting,
    GarageHealth.unknown => unknown,
  };

  // The hero glow tint: the fleet's worst state.
  GarageHealth get worst => overdue > 0
      ? GarageHealth.overdue
      : dueSoon > 0
      ? GarageHealth.dueSoon
      : unknown > 0
      ? GarageHealth.unknown
      : awaiting > 0
      ? GarageHealth.awaiting
      : GarageHealth.ok;

  @override
  bool operator ==(Object other) =>
      other is GarageFleetCounts &&
      other.ok == ok &&
      other.dueSoon == dueSoon &&
      other.overdue == overdue &&
      other.awaiting == awaiting &&
      other.unknown == unknown;
  @override
  int get hashCode => Object.hash(ok, dueSoon, overdue, awaiting, unknown);
}

// Per-truck health + fleet counts from the already-loaded alerts.
({GarageFleetCounts counts, Map<String, ServiceAlert?> worstByTruck})
garageFleetHealth({
  required List<String> truckNumbers,
  required List<ServiceAlert> alerts,
}) {
  final rows = buildTechnicalServiceRows(
    truckNumbers: truckNumbers,
    alerts: alerts,
  );
  final c = <GarageHealth, int>{};
  final worst = <String, ServiceAlert?>{};
  for (final r in rows) {
    worst[r.vehicleNumber] = r.alert;
    final h = garageHealthOf(r.alert);
    c[h] = (c[h] ?? 0) + 1;
  }
  return (
    counts: GarageFleetCounts(
      ok: c[GarageHealth.ok] ?? 0,
      dueSoon: c[GarageHealth.dueSoon] ?? 0,
      overdue: c[GarageHealth.overdue] ?? 0,
      awaiting: c[GarageHealth.awaiting] ?? 0,
      unknown: c[GarageHealth.unknown] ?? 0,
    ),
    worstByTruck: worst,
  );
}

// "Next service" line + ring fraction for a card. Only what the alert
// already says — an OK truck has no due km in the alerts, so its ring is
// a full green "healthy" ring, not an invented distance.
({String text, double ring}) garageNextServiceText(ServiceAlert? a) {
  final h = garageHealthOf(a);
  switch (h) {
    case GarageHealth.ok:
      return (text: 'Up to date', ring: 1);
    case GarageHealth.awaiting:
      return (text: 'Awaiting approval', ring: 1);
    case GarageHealth.unknown:
      return (text: 'Km unknown', ring: 0);
    case GarageHealth.overdue:
      if (a!.overByKm != null) {
        return (
          text: 'Overdue by ${a.overByKm!.toStringAsFixed(0)} km',
          ring: 1,
        );
      }
      if (a.overByDays != null && a.overByDays! > 0) {
        return (text: 'Overdue by ${a.overByDays} days', ring: 1);
      }
      return (text: 'Overdue', ring: 1);
    case GarageHealth.dueSoon:
      final rem = (a!.dueKm != null && a.currentKm != null)
          ? a.dueKm! - a.currentKm!
          : null;
      if (rem == null) return (text: 'Due soon', ring: 0.8);
      return (
        text: '${rem.toStringAsFixed(0)} km left',
        ring: (1 - rem / 1000).clamp(0.05, 0.98).toDouble(),
      );
  }
}

// ---------------- hero ----------------

class GarageHero extends StatefulWidget {
  final GarageFleetCounts? counts;
  // Phone layout (ring beside the scene, legend underneath).
  final bool compact;
  final GarageDensity density;
  const GarageHero({
    super.key,
    required this.counts,
    this.compact = false,
    this.density = kGarageDensity,
  });

  @override
  State<GarageHero> createState() => _GarageHeroState();
}

// One AnimationController (the scene loop). It repaints only the
// CustomPaint (painter listens to it) inside a RepaintBoundary — no
// per-frame setState. Muted automatically while the route is covered
// (TickerMode), stopped in the background, never started with reduced
// motion (static scene).
class _GarageHeroState extends State<GarageHero>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _loop = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 3),
  );
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  void _sync() {
    final run = _foreground && GarageTokens.motion(context);
    if (run && !_loop.isAnimating) {
      _loop.repeat();
    } else if (!run && _loop.isAnimating) {
      _loop.stop();
      _loop.value = 0.25;
    } else if (!run) {
      _loop.value = 0.25;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (mounted) _sync();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final counts = widget.counts;
    final glow = GarageTokens.fill(counts?.worst ?? GarageHealth.ok);
    final scene = RepaintBoundary(
      child: CustomPaint(
        key: const ValueKey('garage-hero-scene'),
        painter: GarageTruckScenePainter(t: _loop, glow: glow),
        child: const SizedBox.expand(),
      ),
    );
    final d = GarageDims.of(widget.density);
    final tight = widget.density == GarageDensity.compact;
    final ring = RepaintBoundary(
      child: FleetHealthRing(
        counts: counts,
        size: widget.compact ? d.ringPhone : d.ringWide,
      ),
    );
    return Container(
      key: const ValueKey('garage-hero'),
      height: widget.compact ? d.heroPhone : d.heroWide,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(GarageTokens.radiusPanel),
        gradient: const LinearGradient(
          colors: [GarageTokens.heroBg, GarageTokens.heroPanel],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        boxShadow: [
          BoxShadow(
            color: glow.withValues(alpha: 0.22),
            blurRadius: 24,
            spreadRadius: 1,
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: widget.compact
          ? Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Expanded(child: scene),
                      Padding(
                        padding: tight
                            ? const EdgeInsets.fromLTRB(4, 6, 10, 2)
                            : const EdgeInsets.fromLTRB(4, 10, 12, 4),
                        child: ring,
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: tight
                      ? const EdgeInsets.fromLTRB(10, 0, 10, 6)
                      : const EdgeInsets.fromLTRB(12, 0, 12, 10),
                  child: FleetHealthLegend(
                    counts: counts,
                    dense: true,
                    fontSize: d.legendPhone,
                  ),
                ),
              ],
            )
          : Row(
              children: [
                Expanded(flex: 3, child: scene),
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: tight ? 10 : 16,
                  ),
                  child: ring,
                ),
                Expanded(
                  flex: 2,
                  child: Padding(
                    padding: tight
                        ? const EdgeInsets.fromLTRB(4, 10, 14, 10)
                        : const EdgeInsets.fromLTRB(4, 16, 16, 16),
                    // Legend on one line per state; scaled down (never
                    // clipped) when space or the text scale demands it.
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'FLEET HEALTH',
                              style: TextStyle(
                                color: GarageTokens.heroMuted,
                                fontSize: tight ? 11 : 12,
                                letterSpacing: 1.4,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            SizedBox(height: tight ? 6 : 8),
                            FleetHealthLegend(
                              counts: counts,
                              fontSize: d.legendWide,
                              vertical: true,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

// Road scrolling, wheels turning, headlight glow, parallax hills.
// [t] is the loop (0..1); repaints are driven by it, not by setState.
class GarageTruckScenePainter extends CustomPainter {
  final Animation<double> t;
  final Color glow;
  GarageTruckScenePainter({required this.t, required this.glow})
    : super(repaint: t);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final v = t.value;
    final w = size.width, h = size.height;
    final roadTop = h * 0.70;

    // Far hills (slow parallax).
    final hills = Paint()
      ..color = GarageTokens.heroRoad.withValues(alpha: 0.55);
    final hillShift = -(v * w * 0.25) % (w * 0.5);
    final hillPath = Path()..moveTo(0, roadTop);
    for (double x = hillShift - w * 0.5; x < w + w * 0.5; x += w * 0.5) {
      hillPath.quadraticBezierTo(
        x + w * 0.25,
        roadTop - h * 0.22,
        x + w * 0.5,
        roadTop,
      );
    }
    hillPath
      ..lineTo(w, roadTop)
      ..close();
    canvas.drawPath(hillPath, hills);

    // Road + scrolling lane dashes.
    canvas.drawRect(
      Rect.fromLTWH(0, roadTop, w, h - roadTop),
      Paint()..color = GarageTokens.heroRoad,
    );
    final lane = Paint()
      ..color = GarageTokens.heroMuted.withValues(alpha: 0.6)
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    const dash = 26.0, gap = 22.0;
    final laneY = roadTop + (h - roadTop) * 0.55;
    final shift = -(v * (dash + gap) * 4) % (dash + gap);
    for (double x = shift - (dash + gap); x < w; x += dash + gap) {
      canvas.drawLine(Offset(x, laneY), Offset(x + dash, laneY), lane);
    }

    // Truck (cab facing right).
    final unit = math.min(w / 6.2, h / 2.6);
    final baseX = w * 0.16, baseY = roadTop + unit * 0.05;
    final bob = math.sin(v * math.pi * 8) * unit * 0.015;
    final box = RRect.fromRectAndRadius(
      Rect.fromLTWH(baseX, baseY - unit * 1.35 + bob, unit * 2.6, unit * 1.05),
      Radius.circular(unit * 0.1),
    );
    final cab = RRect.fromRectAndCorners(
      Rect.fromLTWH(
        baseX + unit * 2.7,
        baseY - unit * 1.05 + bob,
        unit * 1.05,
        unit * 0.75,
      ),
      topLeft: Radius.circular(unit * 0.08),
      topRight: Radius.circular(unit * 0.35),
      bottomLeft: Radius.circular(unit * 0.06),
      bottomRight: Radius.circular(unit * 0.06),
    );

    // Headlight glow ahead of the cab, tinted by fleet health.
    final lightAt = Offset(baseX + unit * 3.75, baseY - unit * 0.48 + bob);
    canvas.drawCircle(
      lightAt.translate(unit * 0.9, 0),
      unit * 1.3,
      Paint()
        ..shader =
            RadialGradient(
              colors: [glow.withValues(alpha: 0.38), glow.withValues(alpha: 0)],
            ).createShader(
              Rect.fromCircle(
                center: lightAt.translate(unit * 0.9, 0),
                radius: unit * 1.3,
              ),
            ),
    );

    canvas.drawRRect(box, Paint()..color = const Color(0xFF334155));
    canvas.drawRRect(
      box,
      Paint()
        ..color = glow.withValues(alpha: 0.5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    canvas.drawRRect(cab, Paint()..color = const Color(0xFF475569));
    // Window.
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        Rect.fromLTWH(
          cab.left + unit * 0.45,
          cab.top + unit * 0.1,
          unit * 0.48,
          unit * 0.3,
        ),
        topRight: Radius.circular(unit * 0.25),
        topLeft: Radius.circular(unit * 0.05),
      ),
      Paint()..color = GarageTokens.heroGlow.withValues(alpha: 0.55),
    );
    // Chassis.
    canvas.drawRect(
      Rect.fromLTWH(
        baseX - unit * 0.05,
        baseY - unit * 0.32 + bob,
        unit * 3.85,
        unit * 0.1,
      ),
      Paint()..color = const Color(0xFF1F2937),
    );
    // Headlight.
    canvas.drawCircle(
      lightAt,
      unit * 0.07,
      Paint()..color = const Color(0xFFFDE68A),
    );

    // Wheels (rotating spokes).
    final angle = v * math.pi * 2 * 3;
    for (final x in [
      baseX + unit * 0.55,
      baseX + unit * 2.0,
      baseX + unit * 3.25,
    ]) {
      final c = Offset(x, baseY - unit * 0.12);
      final r = unit * 0.26;
      canvas.drawCircle(c, r, Paint()..color = const Color(0xFF0F172A));
      canvas.drawCircle(c, r * 0.55, Paint()..color = const Color(0xFF64748B));
      final spoke = Paint()
        ..color = const Color(0xFFCBD5E1)
        ..strokeWidth = 1.6;
      for (var k = 0; k < 3; k++) {
        final a = angle + k * math.pi * 2 / 3;
        canvas.drawLine(
          c,
          c + Offset(math.cos(a), math.sin(a)) * r * 0.5,
          spoke,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant GarageTruckScenePainter old) =>
      old.glow != glow || old.t != t;
}

// ---------------- fleet health ring ----------------

const List<GarageHealth> kRingOrder = [
  GarageHealth.ok,
  GarageHealth.dueSoon,
  GarageHealth.overdue,
  GarageHealth.awaiting,
  GarageHealth.unknown,
];

// Segments + centre total. Sweeps in when it appears and morphs from the
// previous counts when they change (one short implicit animation; none
// with reduced motion).
class FleetHealthRing extends StatefulWidget {
  final GarageFleetCounts? counts;
  final double size;
  const FleetHealthRing({super.key, required this.counts, this.size = 132});

  @override
  State<FleetHealthRing> createState() => _FleetHealthRingState();
}

class _FleetHealthRingState extends State<FleetHealthRing> {
  GarageFleetCounts _from = const GarageFleetCounts();

  @override
  void didUpdateWidget(covariant FleetHealthRing old) {
    super.didUpdateWidget(old);
    if (old.counts != widget.counts && old.counts != null) _from = old.counts!;
  }

  @override
  Widget build(BuildContext context) {
    final to = widget.counts ?? const GarageFleetCounts();
    return TweenAnimationBuilder<double>(
      key: ValueKey('garage-ring-${to.hashCode}'),
      tween: Tween(begin: 0, end: 1),
      duration: GarageTokens.dur(context, GarageTokens.slow),
      curve: GarageTokens.curve,
      builder: (context, p, _) {
        double lerp(GarageHealth h) =>
            _from.of(h) + (to.of(h) - _from.of(h)) * p;
        final values = {for (final h in kRingOrder) h: lerp(h)};
        final total = values.values.fold(0.0, (a, b) => a + b);
        return SizedBox(
          key: const ValueKey('garage-ring'),
          width: widget.size,
          height: widget.size,
          child: CustomPaint(
            painter: _RingPainter(
              values: values,
              sweep: _from.total == 0 ? p : 1,
            ),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.counts == null ? '–' : total.round().toString(),
                      key: const ValueKey('garage-ring-total'),
                      style: TextStyle(
                        color: GarageTokens.heroText,
                        fontSize: widget.size * 0.24,
                        fontWeight: FontWeight.w800,
                        height: 1,
                      ),
                    ),
                    const SizedBox(height: 2),
                    const Text(
                      'TRUCKS',
                      style: TextStyle(
                        color: GarageTokens.heroMuted,
                        fontSize: 10,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _RingPainter extends CustomPainter {
  final Map<GarageHealth, double> values;
  final double sweep;
  _RingPainter({required this.values, required this.sweep});

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.09;
    final rect = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: size.width / 2 - stroke / 2 - 2,
    );
    canvas.drawArc(
      rect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..color = GarageTokens.heroRoad
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke,
    );
    final total = values.values.fold(0.0, (a, b) => a + b);
    if (total <= 0) return;
    const gap = 0.05;
    var start = -math.pi / 2;
    final full = math.pi * 2 * sweep;
    for (final h in kRingOrder) {
      final v = values[h] ?? 0;
      if (v <= 0) continue;
      final len = full * v / total;
      final draw = len - gap;
      if (draw > 0) {
        canvas.drawArc(
          rect,
          start + gap / 2,
          draw,
          false,
          Paint()
            ..color = GarageTokens.fill(h)
            ..style = PaintingStyle.stroke
            ..strokeWidth = stroke
            ..strokeCap = StrokeCap.butt,
        );
      }
      start += len;
    }
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) =>
      old.sweep != sweep || old.values.toString() != values.toString();
}

// Counts per state, counting up with the ring.
class FleetHealthLegend extends StatelessWidget {
  final GarageFleetCounts? counts;
  final bool dense;
  final double? fontSize;
  // One state per line (the wide hero's legend column).
  final bool vertical;
  const FleetHealthLegend({
    super.key,
    required this.counts,
    this.dense = false,
    this.fontSize,
    this.vertical = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = counts;
    final items = [
      for (final h in kRingOrder)
        if (h != GarageHealth.unknown || (c?.unknown ?? 0) > 0) h,
    ];
    return Wrap(
      direction: vertical ? Axis.vertical : Axis.horizontal,
      spacing: dense ? 10 : 12,
      runSpacing: 2,
      children: [
        for (final h in items)
          TweenAnimationBuilder<double>(
            key: ValueKey('garage-legend-${h.name}'),
            tween: Tween(end: (c?.of(h) ?? 0).toDouble()),
            duration: GarageTokens.dur(context, GarageTokens.slow),
            curve: GarageTokens.curve,
            // Rich text (dot + label) so a long label wraps instead of
            // overflowing at large text scales.
            builder: (_, v, _) => Text.rich(
              TextSpan(
                children: [
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Container(
                      width: 8,
                      height: 8,
                      margin: const EdgeInsets.only(right: 5),
                      decoration: BoxDecoration(
                        color: GarageTokens.fill(h),
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                  TextSpan(
                    text:
                        '${c == null ? '–' : v.round()} ${GarageTokens.label(h)}',
                  ),
                ],
              ),
              key: ValueKey('garage-legend-text-${h.name}'),
              style: TextStyle(
                color: GarageTokens.heroText,
                fontSize: fontSize ?? (dense ? 11 : 13),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
      ],
    );
  }
}

// Short screens: the ring + counts only, no scene.
class GarageHeroStrip extends StatelessWidget {
  final GarageFleetCounts? counts;
  final GarageDensity density;
  const GarageHeroStrip({
    super.key,
    required this.counts,
    this.density = kGarageDensity,
  });
  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('garage-hero-strip'),
    padding: EdgeInsets.symmetric(
      horizontal: 12,
      vertical: density == GarageDensity.compact ? 6 : 8,
    ),
    decoration: BoxDecoration(
      color: GarageTokens.heroBg,
      borderRadius: BorderRadius.circular(GarageTokens.radiusCard),
    ),
    child: Row(
      children: [
        FleetHealthRing(counts: counts, size: GarageDims.of(density).stripRing),
        const SizedBox(width: 12),
        Expanded(
          child: FleetHealthLegend(
            counts: counts,
            dense: true,
            fontSize: GarageDims.of(density).legendPhone,
          ),
        ),
      ],
    ),
  );
}

// ---------------- truck card ----------------

Color clusterDotColor(ClusterMotion m) => switch (m) {
  ClusterMotion.moving => GarageTokens.okFill,
  ClusterMotion.idle => GarageTokens.dueSoonFill,
  ClusterMotion.stopped => GarageTokens.awaitingFill,
  ClusterMotion.offline => GarageTokens.unknownFill,
};

class GarageStatusChip extends StatelessWidget {
  final GarageHealth health;
  final String? text;
  final double fontSize;
  const GarageStatusChip({
    super.key,
    required this.health,
    this.text,
    this.fontSize = 10.5,
  });
  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: GarageTokens.dur(context, GarageTokens.normal),
      switchInCurve: GarageTokens.curve,
      child: Container(
        key: ValueKey('garage-status-${health.name}'),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: GarageTokens.bg(health),
          borderRadius: BorderRadius.circular(GarageTokens.radiusChip),
        ),
        child: Text(
          (text ?? GarageTokens.label(health)).toUpperCase(),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: GarageTokens.fg(health),
            fontSize: fontSize,
            fontWeight: FontWeight.w800,
            letterSpacing: 0.3,
          ),
        ),
      ),
    );
  }
}

class GarageOwnershipChip extends StatelessWidget {
  final TruckOwnership ownership;
  final double fontSize;
  const GarageOwnershipChip({
    super.key,
    required this.ownership,
    this.fontSize = 10.5,
  });
  @override
  Widget build(BuildContext context) {
    final (fg, bg) = switch (ownership) {
      TruckOwnership.company => (
        GarageTokens.awaiting,
        GarageTokens.awaitingBg,
      ),
      TruckOwnership.private => (
        const Color(0xFF6D28D9),
        const Color(0xFFF3E8FF),
      ),
      TruckOwnership.notSet => (GarageTokens.unknown, GarageTokens.unknownBg),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(GarageTokens.radiusChip),
      ),
      child: Text(
        truckOwnershipLabel(ownership),
        style: TextStyle(
          color: fg,
          fontSize: fontSize,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _MiniRing extends StatelessWidget {
  final double fraction;
  final GarageHealth health;
  final double size;
  final double stroke;
  const _MiniRing({
    required this.fraction,
    required this.health,
    this.size = 44,
    this.stroke = 5,
  });
  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(end: fraction),
      duration: GarageTokens.dur(context, GarageTokens.slow),
      curve: GarageTokens.curve,
      builder: (_, f, _) => CustomPaint(
        size: Size.square(size),
        painter: _MiniRingPainter(
          fraction: f,
          color: GarageTokens.fill(health),
          stroke: stroke,
        ),
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(
            switch (health) {
              GarageHealth.ok => Icons.check_rounded,
              GarageHealth.dueSoon => Icons.schedule_rounded,
              GarageHealth.overdue => Icons.priority_high_rounded,
              GarageHealth.awaiting => Icons.hourglass_top_rounded,
              GarageHealth.unknown => Icons.help_outline_rounded,
            },
            size: size * 0.42,
            color: GarageTokens.fg(health),
          ),
        ),
      ),
    );
  }
}

class _MiniRingPainter extends CustomPainter {
  final double fraction;
  final Color color;
  final double stroke;
  _MiniRingPainter({
    required this.fraction,
    required this.color,
    this.stroke = 5,
  });
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: size.width / 2 - stroke * 0.8,
    );
    canvas.drawArc(
      rect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..color = GarageTokens.surfaceBorder
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke,
    );
    if (fraction > 0) {
      canvas.drawArc(
        rect,
        -math.pi / 2,
        math.pi * 2 * fraction,
        false,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MiniRingPainter old) =>
      old.fraction != fraction || old.color != color || old.stroke != stroke;
}

class GarageTruckCard extends StatefulWidget {
  final String truckNumber;
  final TruckOwnership ownership;
  final double? km;
  final ServiceAlert? alert;
  final ClusterMotion? gps;
  final bool selected;
  final int index;
  final VoidCallback onTap;
  final VoidCallback onHistory;
  final GarageDensity density;
  const GarageTruckCard({
    super.key,
    required this.truckNumber,
    required this.ownership,
    required this.km,
    required this.alert,
    required this.onTap,
    required this.onHistory,
    this.gps,
    this.selected = false,
    this.index = 0,
    this.density = kGarageDensity,
  });

  @override
  State<GarageTruckCard> createState() => _GarageTruckCardState();
}

// One line: [status ring] [truck no + chips] [km left / odometer] [history].
// The whole card is the tap area; the history button keeps a 40 px target.
class _GarageTruckCardState extends State<GarageTruckCard> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final d = GarageDims.of(widget.density);
    final health = garageHealthOf(widget.alert);
    final next = garageNextServiceText(widget.alert);
    final motion = GarageTokens.motion(context);
    final card = MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapCancel: () => setState(() => _pressed = false),
        onTapUp: (_) => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed && motion ? 0.98 : 1,
          duration: GarageTokens.fast,
          curve: GarageTokens.curve,
          child: AnimatedContainer(
            key: ValueKey('garage-card-${widget.truckNumber}'),
            duration: GarageTokens.dur(context, GarageTokens.fast),
            curve: GarageTokens.curve,
            padding: EdgeInsets.fromLTRB(d.cardPadH, d.cardPadV, 2, d.cardPadV),
            decoration: BoxDecoration(
              color: GarageTokens.surface,
              borderRadius: BorderRadius.circular(GarageTokens.radiusCard - 2),
              border: Border.all(
                color: widget.selected
                    ? GarageTokens.awaitingFill
                    : GarageTokens.surfaceBorder,
                width: widget.selected ? 2 : 1,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: _hover ? 0.10 : 0.04),
                  blurRadius: _hover ? 14 : 6,
                  offset: Offset(0, _hover ? 4 : 2),
                ),
              ],
            ),
            child: Row(
              children: [
                _MiniRing(
                  fraction: next.ring,
                  health: health,
                  size: d.cardRing,
                  stroke: d.cardRingStroke,
                ),
                SizedBox(width: d.cardPadH),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              widget.truckNumber,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppText.body.copyWith(
                                fontWeight: FontWeight.w800,
                                fontSize: d.cardTitle,
                                height: 1.15,
                              ),
                            ),
                          ),
                          if (widget.gps != null) ...[
                            const SizedBox(width: 6),
                            Tooltip(
                              message:
                                  'GPS: ${clusterMotionLabel(widget.gps!)}',
                              child: Container(
                                key: ValueKey('garage-gps-${widget.gps!.name}'),
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: clusterDotColor(widget.gps!),
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      // Chips on one line; they shrink before wrapping.
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        physics: const NeverScrollableScrollPhysics(),
                        child: Row(
                          children: [
                            GarageOwnershipChip(
                              ownership: widget.ownership,
                              fontSize: d.chipFont,
                            ),
                            const SizedBox(width: 4),
                            GarageStatusChip(
                              health: health,
                              fontSize: d.chipFont,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 120),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        next.text,
                        key: ValueKey('garage-next-${widget.truckNumber}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.caption.copyWith(
                          fontSize: 11.5,
                          color: health == GarageHealth.overdue
                              ? GarageTokens.overdue
                              : AppColors.textSecondary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (widget.km != null) ...[
                        const SizedBox(height: 3),
                        SizedBox(
                          key: ValueKey('garage-km-${widget.truckNumber}'),
                          height: d.cardOdometer,
                          child: FittedBox(
                            child: OdometerDigits(km: widget.km),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'View History',
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.history, size: 19),
                  onPressed: widget.onHistory,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    // Staggered entrance for the first ~10 cards only.
    if (!motion || widget.index >= 10) return card;
    final start = (widget.index * 0.06).clamp(0.0, 0.6);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: GarageTokens.slow,
      curve: Interval(start, 1, curve: GarageTokens.curve),
      builder: (_, v, child) => Opacity(
        opacity: v,
        child: Transform.translate(
          offset: Offset(0, (1 - v) * 10),
          child: child,
        ),
      ),
      child: card,
    );
  }
}

// ---------------- detail pieces ----------------

class GarageQuickAction {
  final String id;
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  const GarageQuickAction({
    required this.id,
    required this.label,
    required this.icon,
    required this.onTap,
  });
}

// A 36 px pill inside a 40 px full-height tap area (Material ink).
class GarageQuickActions extends StatelessWidget {
  final List<GarageQuickAction> actions;
  final GarageDensity density;
  const GarageQuickActions({
    super.key,
    required this.actions,
    this.density = kGarageDensity,
  });
  @override
  Widget build(BuildContext context) {
    final d = GarageDims.of(density);
    // At most 4 actions: a plain scrolling row (all built, none lazy).
    return SizedBox(
      height: d.actionTap,
      child: SingleChildScrollView(
        key: const ValueKey('garage-quick-actions'),
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (i, a) in actions.indexed) ...[
              if (i > 0) const SizedBox(width: 6),
              SizedBox(
                key: ValueKey('garage-action-${a.id}'),
                height: d.actionTap,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    customBorder: const StadiumBorder(),
                    onTap: a.onTap,
                    child: Center(
                      child: Container(
                        key: ValueKey('garage-action-pill-${a.id}'),
                        height: d.actionHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: const ShapeDecoration(
                          color: GarageTokens.awaitingBg,
                          shape: StadiumBorder(),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              a.icon,
                              size: d.actionIcon,
                              color: GarageTokens.awaiting,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              a.label,
                              style: TextStyle(
                                color: GarageTokens.awaiting,
                                fontSize: d.actionFont,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// Segmented tabs with a sliding indicator.
class GarageTabSelector extends StatelessWidget {
  final List<String> tabs;
  final int index;
  final ValueChanged<int> onChanged;
  final GarageDensity density;
  const GarageTabSelector({
    super.key,
    required this.tabs,
    required this.index,
    required this.onChanged,
    this.density = kGarageDensity,
  });
  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('garage-tabs'),
      height: GarageDims.of(density).tabsHeight,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: GarageTokens.unknownBg,
        borderRadius: BorderRadius.circular(GarageTokens.radiusChip),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          final w = c.maxWidth / tabs.length;
          return Stack(
            children: [
              AnimatedPositioned(
                duration: GarageTokens.dur(context, GarageTokens.normal),
                curve: GarageTokens.curve,
                left: w * index,
                top: 0,
                bottom: 0,
                width: w,
                child: Container(
                  key: const ValueKey('garage-tab-indicator'),
                  decoration: BoxDecoration(
                    color: GarageTokens.surface,
                    borderRadius: BorderRadius.circular(
                      GarageTokens.radiusChip,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 6,
                      ),
                    ],
                  ),
                ),
              ),
              Row(
                children: [
                  for (var i = 0; i < tabs.length; i++)
                    Expanded(
                      child: InkWell(
                        key: ValueKey('garage-tab-${tabs[i]}'),
                        borderRadius: BorderRadius.circular(
                          GarageTokens.radiusChip,
                        ),
                        onTap: () => onChanged(i),
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              child: AnimatedDefaultTextStyle(
                                duration: GarageTokens.dur(
                                  context,
                                  GarageTokens.fast,
                                ),
                                style: TextStyle(
                                  color: i == index
                                      ? AppColors.textPrimary
                                      : AppColors.textSecondary,
                                  fontWeight: i == index
                                      ? FontWeight.w800
                                      : FontWeight.w600,
                                  fontSize: density == GarageDensity.compact
                                      ? 12.5
                                      : 13,
                                ),
                                child: Text(tabs[i]),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

// Fade-through between tab bodies.
class GarageFadeThrough extends StatelessWidget {
  final Widget child;
  const GarageFadeThrough({super.key, required this.child});
  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: GarageTokens.dur(context, GarageTokens.normal),
    switchInCurve: GarageTokens.curve,
    switchOutCurve: GarageTokens.curve,
    transitionBuilder: (c, a) => FadeTransition(
      opacity: a,
      child: ScaleTransition(
        scale: Tween(begin: 0.98, end: 1.0).animate(a),
        child: c,
      ),
    ),
    layoutBuilder: (current, previous) => Stack(
      alignment: Alignment.topCenter,
      children: [...previous, ?current],
    ),
    child: child,
  );
}

class GarageSection extends StatelessWidget {
  final String title;
  final Widget child;
  final IconData? icon;
  final GarageDensity density;
  const GarageSection({
    super.key,
    required this.title,
    required this.child,
    this.icon,
    this.density = kGarageDensity,
  });
  @override
  Widget build(BuildContext context) => Container(
    margin: EdgeInsets.only(bottom: GarageDims.of(density).sectionGap),
    padding: EdgeInsets.all(GarageDims.of(density).sectionPad),
    decoration: BoxDecoration(
      color: GarageTokens.surface,
      borderRadius: BorderRadius.circular(GarageTokens.radiusCard),
      border: Border.all(color: GarageTokens.surfaceBorder),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 16, color: GarageTokens.awaiting),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                title.toUpperCase(),
                style: AppText.caption.copyWith(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.0,
                ),
              ),
            ),
          ],
        ),
        SizedBox(height: GarageDims.of(density).sectionGap),
        child,
      ],
    ),
  );
}

// Small inline states (no skeletons).
class GarageInlineLoading extends StatelessWidget {
  final String? text;
  const GarageInlineLoading({super.key, this.text});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(GarageTokens.s16),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2.2),
        ),
        if (text != null) ...[
          const SizedBox(width: 10),
          Flexible(child: Text(text!, style: AppText.caption)),
        ],
      ],
    ),
  );
}

class GarageInlineMessage extends StatelessWidget {
  final String text;
  final IconData icon;
  final Color? color;
  final VoidCallback? onRetry;
  const GarageInlineMessage({
    super.key,
    required this.text,
    this.icon = Icons.info_outline,
    this.color,
    this.onRetry,
  });
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(GarageTokens.s16),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color ?? AppColors.textSecondary),
        const SizedBox(height: 6),
        Text(
          text,
          textAlign: TextAlign.center,
          style: AppText.caption.copyWith(color: color),
        ),
        if (onRetry != null) ...[
          const SizedBox(height: 8),
          OutlinedButton(onPressed: onRetry, child: const Text('RETRY')),
        ],
      ],
    ),
  );
}
