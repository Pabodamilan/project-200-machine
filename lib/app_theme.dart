// ---------------- UI REDESIGN — PHASE A: THEME FOUNDATION ----------------
// Design tokens + shared widgets for the new "modern enterprise SaaS" look
// (light surfaces, white cards, soft grey background, electric blue
// primary, deep navy for nav areas). This file is additive only — nothing
// here replaces or removes any existing screen, widget, or the pre-existing
// `AppTheme` class in main.dart (which already owns unrelated
// primaryDark/primaryMid/accent/gradients used throughout the app; see
// main.dart's own AppTheme.light() factory, added alongside those existing
// members rather than as a competing class, to avoid a name collision).
//
// Phase A only wires this into two proof-of-concept screens (Owner
// Dashboard, Vehicle Maintenance Hub) plus the app-wide ThemeData — no
// other screen's code changes. Every other screen keeps working exactly
// as before; many will simply pick up the new default colors/radii/fonts
// passively through ThemeData, since most widgets here don't hardcode
// colors that would override that.
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:google_fonts/google_fonts.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

// ---------------- ANDROID PHONE COMPACT UI ----------------
// The Android app rendered text/icons/padding noticeably larger than the
// web build. These knobs shrink them on Android ONLY (never web, never
// iOS/desktop), applied globally — MyApp's builder (text scale) and
// AppTheme.light() (density, icon size, ListTile/AppCard padding) — so no
// per-screen edits are needed. Adjust here.
//
// Text multiplier on Android. Applied as a MediaQuery textScaler so it
// also reaches the ~370 hard-coded `fontSize:` styles (a textTheme scale
// would not).
const double kMobileUiScale = 0.9;
// The user's system font-size setting is honoured up to this factor
// before kMobileUiScale is applied (bigger accessibility sizes are capped).
const double kMobileMaxSystemTextScale = 1.0;
// Default size for icons that don't set their own (Material default 24).
const double kMobileIconSize = 20;
// AppCard's default inner padding on Android (web keeps AppSpacing.lg).
const double kMobileCardPadding = AppSpacing.md;

// True only for the Android app (not web — kIsWeb is also true for the
// web build opened in an Android browser). Params exist for tests.
bool isCompactMobileUi({bool? isWeb, TargetPlatform? platform}) =>
    !(isWeb ?? kIsWeb) && (platform ?? defaultTargetPlatform) == TargetPlatform.android;

// System scale clamped to kMobileMaxSystemTextScale, then x kMobileUiScale.
TextScaler compactMobileTextScaler(TextScaler system) {
  final clamped = system.clamp(maxScaleFactor: kMobileMaxSystemTextScale);
  return TextScaler.linear(clamped.scale(100) / 100 * kMobileUiScale);
}

// Wraps the whole app (MaterialApp.builder). No-op off Android.
class MobileUiScale extends StatelessWidget {
  final Widget child;
  final bool? isWebOverride;
  final TargetPlatform? platformOverride;
  const MobileUiScale({
    super.key,
    required this.child,
    this.isWebOverride,
    this.platformOverride,
  });

  @override
  Widget build(BuildContext context) {
    if (!isCompactMobileUi(isWeb: isWebOverride, platform: platformOverride)) {
      return child;
    }
    final mq = MediaQuery.of(context);
    return MediaQuery(
      data: mq.copyWith(textScaler: compactMobileTextScaler(mq.textScaler)),
      child: child,
    );
  }
}

// ---------------- DESIGN TOKENS ----------------

class AppColors {
  AppColors._();

  static const Color navy = Color(0xFF0B1B3A);
  static const Color navySoft = Color(0xFF12254D);

  static const Color primary = Color(0xFF2563EB);
  static const Color primaryDark = Color(0xFF1D4ED8);
  static const Color primarySoft = Color(0xFFEAF1FF);

  static const Color background = Color(0xFFF4F6FA);
  static const Color card = Color(0xFFFFFFFF);
  static const Color border = Color(0xFFE5E9F2);

  static const Color textPrimary = Color(0xFF0F172A);
  static const Color textSecondary = Color(0xFF64748B);
  static const Color textMuted = Color(0xFF94A3B8);

  static const Color success = Color(0xFF16A34A);
  static const Color successBg = Color(0xFFE8F7EE);
  static const Color warning = Color(0xFFF59E0B);
  static const Color warningBg = Color(0xFFFFF4DD);
  static const Color danger = Color(0xFFDC2626);
  static const Color dangerBg = Color(0xFFFDECEC);
  static const Color info = Color(0xFF0EA5E9);
}

class AppRadius {
  AppRadius._();
  static const double card = 16;
  static const double button = 12;
  static const double chip = 999;
}

class AppSpacing {
  AppSpacing._();
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}

class AppShadows {
  AppShadows._();

  // Very soft — blur 16, y-offset 4, 6% black, as specified.
  static List<BoxShadow> soft = [
    BoxShadow(
      color: Colors.black.withOpacity(0.06),
      blurRadius: 16,
      offset: const Offset(0, 4),
    ),
  ];
}

// ---------------- TYPOGRAPHY ----------------

// Inter has no Sinhala glyphs at all — without an explicit fallback, any
// Sinhala-script text (site/driver names, free-text notes, anything a user
// typed in Sinhala) would silently render as tofu boxes once Inter becomes
// the app's primary font. Noto Sans Sinhala covers that; it's requested via
// google_fonts (so it works identically on web, where there's no guarantee
// a Sinhala-capable system font is installed) alongside the plain family
// name (so an OS that already ships a Sinhala system font under that name
// resolves it immediately, with no network fetch at all).
List<String> get appSinhalaFontFallback => [
  GoogleFonts.notoSansSinhala().fontFamily ?? 'Noto Sans Sinhala',
  'Noto Sans Sinhala',
];

class AppText {
  AppText._();

  // GoogleFonts.inter() itself has no fontFamilyFallback parameter — the
  // fallback is applied via copyWith() on the TextStyle it returns.
  static TextStyle get title => GoogleFonts.inter(
    fontSize: 22,
    fontWeight: FontWeight.w700,
    color: AppColors.textPrimary,
  ).copyWith(fontFamilyFallback: appSinhalaFontFallback);

  static TextStyle get section => GoogleFonts.inter(
    fontSize: 16,
    fontWeight: FontWeight.w600,
    color: AppColors.textPrimary,
  ).copyWith(fontFamilyFallback: appSinhalaFontFallback);

  static TextStyle get body => GoogleFonts.inter(
    fontSize: 14,
    fontWeight: FontWeight.w400,
    color: AppColors.textPrimary,
  ).copyWith(fontFamilyFallback: appSinhalaFontFallback);

  static TextStyle get caption => GoogleFonts.inter(
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: AppColors.textSecondary,
  ).copyWith(fontFamilyFallback: appSinhalaFontFallback);

  static TextStyle get kpiNumber => GoogleFonts.inter(
    fontSize: 28,
    fontWeight: FontWeight.w700,
    color: AppColors.textPrimary,
  ).copyWith(fontFamilyFallback: appSinhalaFontFallback);
}

// ---------------- ICONS ----------------
// Only a lookup map for icons already used around the app (by concept, not
// by screen) — nothing wires these into existing screens yet; that's a
// later phase. Values are Lucide icons so a future screen-by-screen icon
// migration has a single, consistent source to pull from.
class AppIcons {
  AppIcons._();

  static const Map<String, IconData> map = {
    'dashboard': LucideIcons.layoutDashboard,
    'truck': LucideIcons.truck,
    'wrench': LucideIcons.wrench,
    'users': LucideIcons.users,
    'map-pin': LucideIcons.mapPin,
    'file-text': LucideIcons.fileText,
    'camera': LucideIcons.camera,
    'mic': LucideIcons.mic,
    'star': LucideIcons.star,
    'bell': LucideIcons.bell,
    'settings': LucideIcons.settings,
    'log-out': LucideIcons.logOut,
    'search': LucideIcons.search,
    'plus': LucideIcons.plus,
    'check': LucideIcons.check,
    'x': LucideIcons.x,
  };
}

// ---------------- MOTION ----------------

// Fade + slight slide, 200ms — used as the app-wide default Material page
// transition (see AppTheme.light()'s pageTransitionsTheme in main.dart).
// This is a NEW, separate transition from the existing FadeSlideRoute
// (350ms, used explicitly by many existing web navigation call sites) —
// that one is untouched; this only affects routes that don't specify their
// own transition (plain MaterialPageRoute pushes), which is a passive,
// app-wide visual change the task explicitly asked for.
class AppPageTransitionsBuilder extends PageTransitionsBuilder {
  const AppPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.of(context).disableAnimations) return child;
    final curved = CurvedAnimation(parent: animation, curve: Curves.easeOut);
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.03),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      ),
    );
  }
}

// Staggered entrance for a column/grid of cards — 30-50ms delay per item,
// capped at the 8th item so a long list doesn't keep pushing visible
// entries further out. Distinct from main.dart's existing (private,
// different-file-scoped) _WebStaggeredFadeIn, which stays as-is wherever
// it's already used; this is the new foundation's equivalent for anything
// built with the new shared widgets below.
class AppStaggeredFadeIn extends StatefulWidget {
  final int index;
  final Widget child;
  final Duration perItemDelay;

  const AppStaggeredFadeIn({
    super.key,
    required this.index,
    required this.child,
    this.perItemDelay = const Duration(milliseconds: 40),
  });

  @override
  State<AppStaggeredFadeIn> createState() => _AppStaggeredFadeInState();
}

class _AppStaggeredFadeInState extends State<AppStaggeredFadeIn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fade;
  late final Animation<Offset> _slide;

  @override
  void initState() {
    super.initState();
    final reduceMotion = WidgetsBinding
        .instance
        .platformDispatcher
        .accessibilityFeatures
        .disableAnimations;
    _controller = AnimationController(
      vsync: this,
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 260),
    );
    _fade = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _slide = Tween<Offset>(begin: const Offset(0, 0.08), end: Offset.zero)
        .animate(_fade);
    final cappedIndex = widget.index.clamp(0, 7);
    final delay = reduceMotion
        ? Duration.zero
        : widget.perItemDelay * cappedIndex;
    if (delay == Duration.zero) {
      _controller.forward();
    } else {
      Future.delayed(delay, () {
        if (mounted) _controller.forward();
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _fade,
      child: SlideTransition(position: _slide, child: widget.child),
    );
  }
}

// ---------------- SHARED WIDGETS ----------------

// White card, radius 16, soft border + shadow, optional tap with ripple and
// a subtle press-down scale (0.97).
class AppCard extends StatefulWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  const AppCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppSpacing.lg),
    this.onTap,
  });

  @override
  State<AppCard> createState() => _AppCardState();
}

class _AppCardState extends State<AppCard> {
  double _scale = 1.0;

  // Default padding shrinks to kMobileCardPadding under the compact
  // (Android) theme; an explicitly passed padding is always respected.
  EdgeInsetsGeometry _effectivePadding(BuildContext context) {
    if (widget.padding == const EdgeInsets.all(AppSpacing.lg) &&
        Theme.of(context).visualDensity == VisualDensity.compact) {
      return const EdgeInsets.all(kMobileCardPadding);
    }
    return widget.padding;
  }

  void _setPressed(bool pressed) {
    if (widget.onTap == null) return;
    if (MediaQuery.of(context).disableAnimations) return;
    setState(() => _scale = pressed ? 0.97 : 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final card = AnimatedScale(
      scale: _scale,
      duration: const Duration(milliseconds: 100),
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: AppColors.border),
          boxShadow: AppShadows.soft,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.card),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onTap,
              onTapDown: (_) => _setPressed(true),
              onTapUp: (_) => _setPressed(false),
              onTapCancel: () => _setPressed(false),
              child: Padding(padding: _effectivePadding(context), child: widget.child),
            ),
          ),
        ),
      ),
    );
    return card;
  }
}

// Icon + label + big animated number, optional delta line (e.g. "+12%" in
// success/danger color depending on sign).
class KpiCard extends StatefulWidget {
  final IconData icon;
  final String label;
  final num value;
  final String? valuePrefix;
  final String? valueSuffix;
  final double? delta;
  final String? deltaLabel;
  // Optional per-instance accent, for a row of KPIs where the icon color
  // itself is useful at-a-glance information (e.g. distinguishing several
  // "Total X" counts) — defaults to the uniform primary/primarySoft pair
  // used everywhere else in the new design system when omitted.
  final Color? iconColor;
  final Color? iconBackground;

  const KpiCard({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    this.valuePrefix,
    this.valueSuffix,
    this.delta,
    this.deltaLabel,
    this.iconColor,
    this.iconBackground,
  });

  @override
  State<KpiCard> createState() => _KpiCardState();
}

class _KpiCardState extends State<KpiCard> {
  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.of(context).disableAnimations;
    final delta = widget.delta;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: widget.iconBackground ??
                      (widget.iconColor?.withOpacity(0.12) ??
                          AppColors.primarySoft),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  widget.icon,
                  color: widget.iconColor ?? AppColors.primary,
                  size: 20,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  widget.label,
                  style: AppText.caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          TweenAnimationBuilder<double>(
            tween: Tween<double>(
              begin: 0,
              end: widget.value.toDouble(),
            ),
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 600),
            curve: Curves.easeOutCubic,
            builder: (context, animatedValue, _) {
              final isWhole = widget.value == widget.value.roundToDouble();
              final display = isWhole
                  ? animatedValue.round().toString()
                  : animatedValue.toStringAsFixed(1);
              return Text(
                '${widget.valuePrefix ?? ''}$display${widget.valueSuffix ?? ''}',
                style: AppText.kpiNumber,
              );
            },
          ),
          if (delta != null) ...[
            const SizedBox(height: AppSpacing.xs),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  delta >= 0 ? LucideIcons.trendingUp : LucideIcons.trendingDown,
                  size: 14,
                  color: delta >= 0 ? AppColors.success : AppColors.danger,
                ),
                const SizedBox(width: 4),
                Text(
                  widget.deltaLabel ??
                      '${delta >= 0 ? '+' : ''}${delta.toStringAsFixed(1)}%',
                  style: AppText.caption.copyWith(
                    color: delta >= 0 ? AppColors.success : AppColors.danger,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

// Status -> color chip. Looks up the status text (case-insensitive) against
// a small set of known buckets; anything unrecognized falls back to a
// neutral grey rather than guessing.
class StatusChip extends StatelessWidget {
  final String status;

  const StatusChip({super.key, required this.status});

  static const Set<String> _success = {
    'good',
    'suitable',
    'completed',
    'active',
    'approved',
    'verified',
    'closed',
    'diagnosed',
    'safe to run',
    'repair created',
    'paid',
    'pass',
  };
  static const Set<String> _danger = {
    'bad',
    'not suitable',
    'not_suitable',
    'rejected',
    'failed',
    'critical',
    'high',
    'do not run',
    'fail',
  };
  static const Set<String> _warning = {
    'replace',
    'pending',
    'needs attention',
    'medium',
    'restricted',
    'under review',
    'partial',
    'returned',
    'not billed',
  };
  static const Set<String> _info = {
    'in progress',
    'running',
    'low',
    'open',
    'in repair',
    'final inspection',
    'pending approval',
    'quoting',
  };

  (Color, Color) _colorsFor(String normalized) {
    if (_success.contains(normalized)) return (AppColors.success, AppColors.successBg);
    if (_danger.contains(normalized)) return (AppColors.danger, AppColors.dangerBg);
    if (_warning.contains(normalized)) return (AppColors.warning, AppColors.warningBg);
    if (_info.contains(normalized)) return (AppColors.info, AppColors.primarySoft);
    return (AppColors.textSecondary, AppColors.background);
  }

  @override
  Widget build(BuildContext context) {
    final normalized = status.trim().toLowerCase().replaceAll('_', ' ');
    final (fg, bg) = _colorsFor(normalized);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.chip),
      ),
      child: AnimatedDefaultTextStyle(
        duration: const Duration(milliseconds: 200),
        style: AppText.caption.copyWith(color: fg, fontWeight: FontWeight.w600),
        child: Text(status.toUpperCase()),
      ),
    );
  }
}

// Title + optional trailing action — used above a card grid/list/section.
class SectionHeader extends StatelessWidget {
  final String title;
  final String? actionLabel;
  final VoidCallback? onAction;

  const SectionHeader({
    super.key,
    required this.title,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(child: Text(title, style: AppText.section)),
        if (actionLabel != null && onAction != null)
          TextButton(onPressed: onAction, child: Text(actionLabel!)),
      ],
    );
  }
}

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? hint;
  final String? actionLabel;
  final VoidCallback? onAction;

  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.hint,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: AppColors.textMuted),
            const SizedBox(height: AppSpacing.md),
            Text(title, style: AppText.section, textAlign: TextAlign.center),
            if (hint != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                hint!,
                style: AppText.caption,
                textAlign: TextAlign.center,
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: AppSpacing.lg),
              ElevatedButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

class LoadingState extends StatelessWidget {
  final String? message;
  const LoadingState({super.key, this.message});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(
            color: AppColors.primary,
            strokeWidth: 2.5,
          ),
          if (message != null) ...[
            const SizedBox(height: AppSpacing.md),
            Text(message!, style: AppText.caption),
          ],
        ],
      ),
    );
  }
}

class ErrorState extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const ErrorState({super.key, required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(LucideIcons.alertCircle, size: 36, color: AppColors.danger),
            const SizedBox(height: AppSpacing.md),
            Text(message, style: AppText.body, textAlign: TextAlign.center),
            const SizedBox(height: AppSpacing.lg),
            OutlinedButton.icon(
              onPressed: onRetry,
              icon: const Icon(LucideIcons.refreshCw, size: 16),
              label: const Text('RETRY'),
            ),
          ],
        ),
      ),
    );
  }
}

// Shared confirm dialog in the new look — returns true only if the user
// tapped the confirm action.
Future<bool> showAppConfirmDialog({
  required BuildContext context,
  required String title,
  required String message,
  String confirmLabel = 'Confirm',
  bool destructive = false,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
      ),
      title: Text(title, style: AppText.section),
      content: Text(message, style: AppText.body),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('Cancel'),
        ),
        destructive
            ? ElevatedButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.danger,
                ),
                child: Text(confirmLabel),
              )
            : ElevatedButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(confirmLabel),
              ),
      ],
    ),
  );
  return result ?? false;
}

// Standard page shell: soft-grey background, centred max-width-1200 content
// on web (so a wide desktop browser doesn't stretch content edge-to-edge),
// standard padding. Purely a layout/background convenience — still just a
// Scaffold underneath, so it doesn't change navigation/AppBar behavior.
class AppPageScaffold extends StatelessWidget {
  final PreferredSizeWidget? appBar;
  final Widget body;
  final Widget? floatingActionButton;

  const AppPageScaffold({
    super.key,
    this.appBar,
    required this.body,
    this.floatingActionButton,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: appBar,
      floatingActionButton: floatingActionButton,
      body: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: kIsWeb ? 1200 : double.infinity,
          ),
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: body,
          ),
        ),
      ),
    );
  }
}

// ---------------- GARAGE DESIGN TOKENS ----------------
// Semantic service-health colours + the dark "workshop" panels (hero,
// Vehicle Meter cluster). Every *text* colour here meets WCAG AA (>= 4.5:1)
// on the surface it is used on: fg on white / its own bg, heroText /
// heroMuted on heroBg. The brighter `*Fill` colours are for rings, bars and
// dots only (non-text, >= 3:1).
enum GarageHealth { ok, dueSoon, overdue, awaiting, unknown }

class GarageTokens {
  GarageTokens._();

  // Status text (AA on white and on the matching *Bg).
  static const Color ok = Color(0xFF15803D); // 5.0:1
  static const Color dueSoon = Color(0xFFB45309); // 5.0:1
  static const Color overdue = Color(0xFFB91C1C); // 6.5:1
  static const Color awaiting = Color(0xFF1D4ED8); // 6.7:1
  static const Color unknown = Color(0xFF475569); // 7.6:1
  // Status fills (rings, bars, dots, glow).
  static const Color okFill = Color(0xFF22C55E);
  static const Color dueSoonFill = Color(0xFFF59E0B);
  static const Color overdueFill = Color(0xFFEF4444);
  static const Color awaitingFill = Color(0xFF3B82F6);
  static const Color unknownFill = Color(0xFF94A3B8);
  // Light tints behind status chips.
  static const Color okBg = Color(0xFFE8F7EE);
  static const Color dueSoonBg = Color(0xFFFFF4DD);
  static const Color overdueBg = Color(0xFFFDECEC);
  static const Color awaitingBg = Color(0xFFE8EFFE);
  static const Color unknownBg = Color(0xFFF1F5F9);

  // Dark workshop panels.
  static const Color heroBg = Color(0xFF0B1220);
  static const Color heroPanel = Color(0xFF111A2E);
  static const Color heroRoad = Color(0xFF1E293B);
  static const Color heroGlow = Color(0xFF38BDF8);
  static const Color heroText = Color(0xFFE2E8F0); // 14.9:1 on heroBg
  static const Color heroMuted = Color(0xFF94A3B8); // 7.0:1 on heroBg

  // Light surfaces.
  static const Color surface = Color(0xFFFFFFFF);
  static const Color surfaceAlt = Color(0xFFF8FAFC);
  static const Color surfaceBorder = Color(0xFFE2E8F0);

  // Spacing / radii / elevation.
  static const double s8 = 8, s12 = 12, s16 = 16, s24 = 24;
  static const double radiusCard = 16, radiusPanel = 20, radiusChip = 999;
  static const double elevationCard = 1, elevationHover = 6;

  // Motion.
  static const Duration fast = Duration(milliseconds: 200);
  static const Duration normal = Duration(milliseconds: 300);
  static const Duration slow = Duration(milliseconds: 500);
  static const Curve curve = Curves.easeOutCubic;

  // Reduced motion (MediaQuery.disableAnimations) -> Duration.zero.
  static bool motion(BuildContext context) => !(MediaQuery.maybeOf(context)?.disableAnimations ?? false);
  static Duration dur(BuildContext context, Duration d) => motion(context) ? d : Duration.zero;

  static Color fg(GarageHealth h) => switch (h) {
        GarageHealth.ok => ok,
        GarageHealth.dueSoon => dueSoon,
        GarageHealth.overdue => overdue,
        GarageHealth.awaiting => awaiting,
        GarageHealth.unknown => unknown,
      };
  static Color fill(GarageHealth h) => switch (h) {
        GarageHealth.ok => okFill,
        GarageHealth.dueSoon => dueSoonFill,
        GarageHealth.overdue => overdueFill,
        GarageHealth.awaiting => awaitingFill,
        GarageHealth.unknown => unknownFill,
      };
  static Color bg(GarageHealth h) => switch (h) {
        GarageHealth.ok => okBg,
        GarageHealth.dueSoon => dueSoonBg,
        GarageHealth.overdue => overdueBg,
        GarageHealth.awaiting => awaitingBg,
        GarageHealth.unknown => unknownBg,
      };
  static String label(GarageHealth h) => switch (h) {
        GarageHealth.ok => 'OK',
        GarageHealth.dueSoon => 'Due soon',
        GarageHealth.overdue => 'Overdue',
        GarageHealth.awaiting => 'Awaiting approval',
        GarageHealth.unknown => 'Unknown',
      };
}

// ---------------- GARAGE DENSITY ----------------
// Every Garage widget takes a `density` (default kGarageDensity) and reads
// its sizes from GarageDims.of(density). Flip this ONE constant to go back
// to the roomier first redesign.
enum GarageDensity { compact, comfortable }

const GarageDensity kGarageDensity = GarageDensity.compact;

class GarageDims {
  // Hero.
  final double heroPhone, heroWide, ringPhone, ringWide, legendPhone, legendWide;
  // Below this screen height the hero is the slim strip.
  final double stripBelowHeight, stripRing;
  // Truck cards.
  final double cardPadV, cardPadH, cardRing, cardRingStroke, cardTitle, chipFont, cardGap, cardOdometer, cardExtent;
  // Detail.
  final double digitHeight, clusterPad, gaugeW, gaugeH, kmhFont, actionHeight, actionTap, actionIcon, actionFont,
      tabsHeight, stickyExtent, sectionPad, sectionGap, titleFont, nextRowPadV;
  const GarageDims({
    required this.heroPhone,
    required this.heroWide,
    required this.ringPhone,
    required this.ringWide,
    required this.legendPhone,
    required this.legendWide,
    required this.stripBelowHeight,
    required this.stripRing,
    required this.cardPadV,
    required this.cardPadH,
    required this.cardRing,
    required this.cardRingStroke,
    required this.cardTitle,
    required this.chipFont,
    required this.cardGap,
    required this.cardOdometer,
    required this.cardExtent,
    required this.digitHeight,
    required this.clusterPad,
    required this.gaugeW,
    required this.gaugeH,
    required this.kmhFont,
    required this.actionHeight,
    required this.actionTap,
    required this.actionIcon,
    required this.actionFont,
    required this.tabsHeight,
    required this.stickyExtent,
    required this.sectionPad,
    required this.sectionGap,
    required this.titleFont,
    required this.nextRowPadV,
  });

  static const compact = GarageDims(
    heroPhone: 132,
    heroWide: 172,
    ringPhone: 68,
    ringWide: 96,
    legendPhone: 10.5,
    legendWide: 12,
    stripBelowHeight: 720,
    stripRing: 40,
    cardPadV: 8,
    cardPadH: 10,
    cardRing: 34,
    cardRingStroke: 4,
    cardTitle: 15,
    chipFont: 11,
    cardGap: 6,
    cardOdometer: 15,
    cardExtent: 64,
    digitHeight: 30,
    clusterPad: 12,
    gaugeW: 64,
    gaugeH: 46,
    kmhFont: 24,
    actionHeight: 36,
    actionTap: 40,
    actionIcon: 18,
    actionFont: 12,
    tabsHeight: 36,
    stickyExtent: 92,
    sectionPad: 12,
    sectionGap: 8,
    titleFont: 17,
    nextRowPadV: 6,
  );

  static const comfortable = GarageDims(
    heroPhone: 190,
    heroWide: 240,
    ringPhone: 96,
    ringWide: 132,
    legendPhone: 11,
    legendWide: 13,
    stripBelowHeight: 560,
    stripRing: 48,
    cardPadV: 12,
    cardPadH: 12,
    cardRing: 44,
    cardRingStroke: 5,
    cardTitle: 15,
    chipFont: 10.5,
    cardGap: 8,
    cardOdometer: 20,
    cardExtent: 112,
    digitHeight: 38,
    clusterPad: 16,
    gaugeW: 86,
    gaugeH: 62,
    kmhFont: 30,
    actionHeight: 40,
    actionTap: 40,
    actionIcon: 18,
    actionFont: 14,
    tabsHeight: 40,
    stickyExtent: 100,
    sectionPad: 16,
    sectionGap: 12,
    titleFont: 20,
    nextRowPadV: 8,
  );

  static GarageDims of(GarageDensity d) => d == GarageDensity.compact ? compact : comfortable;
}
