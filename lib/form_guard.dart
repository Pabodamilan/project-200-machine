// Data-entry safety for supervisor forms:
//  * UnsavedChangesGuard — the Android back button / back gesture (and a
//    web browser "back" into the app's history) asks before throwing away
//    typed data; with nothing typed it just closes, exactly as before.
//  * FormDraftStore — a tiny persisted draft (SharedPreferences, JSON) of a
//    form's unsaved fields, so a process kill (e.g. Android killing the app
//    while the camera is open) does not lose what was typed. Cleared on a
//    successful save or an explicit discard.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<bool> confirmDiscardChanges(BuildContext context) async {
  final yes = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const ValueKey('discard-confirm'),
      title: const Text('Discard unsaved entry?'),
      content: const Text('What you typed has not been saved yet.'),
      actions: [
        TextButton(
          key: const ValueKey('discard-no'),
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('KEEP EDITING'),
        ),
        FilledButton(
          key: const ValueKey('discard-yes'),
          style: FilledButton.styleFrom(backgroundColor: Colors.red[700]),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('DISCARD'),
        ),
      ],
    ),
  );
  return yes == true;
}

// Wrap a form (a screen's body or a dialog). The route never pops by
// itself: back asks first when [isDirty]. [onDiscard] runs before closing
// after a confirmed discard (e.g. clear the draft). [exitAppWhenRoot]: on
// the first route (nothing to pop) a clean back leaves the app as before.
class UnsavedChangesGuard extends StatelessWidget {
  final bool Function() isDirty;
  final Widget child;
  final VoidCallback? onDiscard;
  final bool exitAppWhenRoot;
  const UnsavedChangesGuard({
    super.key,
    required this.isDirty,
    required this.child,
    this.onDiscard,
    this.exitAppWhenRoot = false,
  });

  static Future<void> handleBack(
    BuildContext context, {
    required bool Function() isDirty,
    VoidCallback? onDiscard,
    bool exitAppWhenRoot = false,
    Object? result,
  }) async {
    final nav = Navigator.of(context);
    if (isDirty()) {
      if (!await confirmDiscardChanges(context)) return;
      onDiscard?.call();
    }
    if (nav.canPop()) {
      nav.pop(result);
    } else if (exitAppWhenRoot) {
      await SystemNavigator.pop();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          handleBack(context, isDirty: isDirty, onDiscard: onDiscard, exitAppWhenRoot: exitAppWhenRoot, result: result);
        },
        child: child,
      );
}

class FormDraftStore {
  FormDraftStore._();
  static String _key(String form, String owner) => 'form_draft::$form::$owner';

  static Future<Map<String, dynamic>?> load(String form, String owner) async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key(form, owner));
      if (raw == null || raw.isEmpty) return null;
      final v = jsonDecode(raw);
      return v is Map<String, dynamic> ? v : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> save(String form, String owner, Map<String, dynamic> fields) async {
    try {
      final clean = {for (final e in fields.entries) if (e.value != null && e.value != '') e.key: e.value};
      final prefs = await SharedPreferences.getInstance();
      if (clean.isEmpty) {
        await prefs.remove(_key(form, owner));
      } else {
        await prefs.setString(_key(form, owner), jsonEncode(clean));
      }
    } catch (_) {
      // A draft is best-effort; never block the form.
    }
  }

  static Future<void> clear(String form, String owner) async {
    try {
      await (await SharedPreferences.getInstance()).remove(_key(form, owner));
    } catch (_) {}
  }
}

// Debounced draft writes for a State: call [schedule] on every change,
// [flush] before risky moments (opening the camera).
class DraftSaver {
  final String form;
  final String owner;
  final Map<String, dynamic> Function() read;
  final Duration delay;
  Timer? _t;
  DraftSaver({required this.form, required this.owner, required this.read, this.delay = const Duration(milliseconds: 400)});

  void schedule() {
    _t?.cancel();
    _t = Timer(delay, flush);
  }

  Future<void> flush() {
    _t?.cancel();
    return FormDraftStore.save(form, owner, read());
  }

  Future<void> clear() {
    _t?.cancel();
    return FormDraftStore.clear(form, owner);
  }

  void dispose() => _t?.cancel();
}
