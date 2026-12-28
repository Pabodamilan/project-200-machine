// SUPER ADMIN — who may manage admin / owner accounts.
//
// users/{uid}.isSuperAdmin (bool; absent = false) only counts on an 'admin'
// or 'owner' account. A Super Admin can create admin / owner accounts,
// change anyone's role (including to / from admin / owner), disable or
// delete an admin, and grant / revoke Super Admin. A normal admin / owner
// sees admin and owner rows read-only. Every such write goes through the
// guarded functions below (the UI hides the buttons too, but a stale
// screen or a deep link still hits these checks) and writes an
// append-only users/{uid}/events entry in the SAME batch:
//   {action, field, oldValue, newValue, actorUid, actorName, at}
// Guards that need the whole team (last Super Admin) read the Super Admin
// list once, at action time.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

const String kRoleAdmin = 'admin';
const String kRoleOwner = 'owner';

// Every role the app knows, in the order a role picker lists them.
const List<String> kAllUserRoles = [
  'supervisor',
  'field_worker',
  'driver',
  'management',
  'unloading_site',
  'technical',
  kRoleAdmin,
  kRoleOwner,
];

const Map<String, String> kRoleLabels = {
  'supervisor': 'Supervisor',
  'field_worker': 'Field Worker (Driver / Operator)',
  'driver': 'Driver',
  'management': 'Management (website only)',
  'unloading_site': 'Unloading Site (read-only)',
  'technical': 'Technical (mechanic / engineer)',
  kRoleAdmin: 'Admin',
  kRoleOwner: 'Owner',
};

class AdminAuditAction {
  static const adminCreated = 'ADMIN_CREATED';
  static const roleChanged = 'ROLE_CHANGED';
  static const userDisabled = 'USER_DISABLED';
  static const userDeleted = 'USER_DELETED';
  static const superAdminGranted = 'SUPER_ADMIN_GRANTED';
  static const superAdminRevoked = 'SUPER_ADMIN_REVOKED';
  static const manualEntryChanged = 'MANUAL_ENTRY_CHANGED';
  static const autoBillNumberChanged = 'AUTO_BILL_NUMBER_CHANGED';
}

// users/{uid}.manualEntryAllowed (bool). Missing = true, so nobody changes
// by surprise. False: the supervisor starts loads by QR scan only (Start
// New Work offers "Other work" only).
bool manualEntryAllowed(Map<String, dynamic>? userData) => userData?['manualEntryAllowed'] != false;

const String kManualEntryOffMessage = 'Manual entry is turned off. Use the QR scan.';


bool isAdminOrOwnerRole(Object? role) => role == kRoleAdmin || role == kRoleOwner;

// True only for an admin / owner account with isSuperAdmin == true.
bool isSuperAdmin(Map<String, dynamic>? userData) =>
    isAdminOrOwnerRole(userData?['role']) && userData?['isSuperAdmin'] == true;

bool isUserDisabled(Map<String, dynamic>? userData) => userData?['disabled'] == true;

// May [actor] edit / disable / delete / grant permissions on [target]?
// Admin and owner accounts: Super Admin only. Every other account: exactly
// as before this feature (Manage Users is an admin screen and the Firestore
// rules already limit user writes to admin / owner).
bool canManageUser(Map<String, dynamic>? actor, Map<String, dynamic>? target) =>
    isSuperAdmin(actor) || !isAdminOrOwnerRole(target?['role']);

// Add User role choices for this viewer (in the existing order). Admin and
// Owner only for a Super Admin; Technical for admin / owner (unchanged).
List<String> addUserRoleChoices(Map<String, dynamic>? viewer) {
  final adminish = isAdminOrOwnerRole(viewer?['role']);
  final superAdmin = isSuperAdmin(viewer);
  return [
    'supervisor',
    if (superAdmin) kRoleOwner,
    'field_worker',
    'management',
    'unloading_site',
    if (adminish) 'technical',
    if (superAdmin) kRoleAdmin,
  ];
}

class AdminActionDenied implements Exception {
  final String message;
  const AdminActionDenied(this.message);
  @override
  String toString() => message;
}

class AdminActor {
  final String uid;
  final String name;
  final Map<String, dynamic>? data;
  const AdminActor({required this.uid, required this.name, required this.data});
}

// One audit event (users/{uid}/events). Public for tests.
Map<String, dynamic> buildAdminAuditEvent(String action, AdminActor actor,
        {required String field, Object? oldValue, Object? newValue}) =>
    _event(action, actor, field: field, oldValue: oldValue, newValue: newValue);

// The USER_DELETED entry (written in the same batch as the delete; in real
// Firestore it stays under users/{uid}/events after the doc is gone).
Map<String, dynamic> userDeletedEvent(AdminActor actor, Map<String, dynamic> target) => _event(
      AdminAuditAction.userDeleted,
      actor,
      field: 'user',
      oldValue: {'name': target['name'], 'email': target['email'], 'role': target['role']},
      newValue: null,
    );

Map<String, dynamic> _event(String action, AdminActor actor,
        {required String field, Object? oldValue, Object? newValue, Map<String, dynamic> extra = const {}}) =>
    {
      'action': action,
      'field': field,
      'oldValue': oldValue,
      'newValue': newValue,
      ...extra,
      'actorUid': actor.uid,
      'actorName': actor.name,
      'at': FieldValue.serverTimestamp(),
    };

// Super Admins that still count (admin / owner role, not disabled).
Future<List<String>> activeSuperAdminUids(FirebaseFirestore db) async {
  final snap = await db.collection('users').where('isSuperAdmin', isEqualTo: true).get();
  return [
    for (final d in snap.docs)
      if (isSuperAdmin(d.data()) && !isUserDisabled(d.data())) d.id,
  ];
}

Future<Map<String, dynamic>> _target(FirebaseFirestore db, String uid) async {
  final d = (await db.collection('users').doc(uid).get()).data();
  if (d == null) throw const AdminActionDenied('That user no longer exists.');
  return d;
}

// Would this change leave nobody able to manage admins?
Future<void> _guardLastSuperAdmin(FirebaseFirestore db, String targetUid, Map<String, dynamic> target) async {
  if (!isSuperAdmin(target) || isUserDisabled(target)) return;
  final active = await activeSuperAdminUids(db);
  if (active.where((u) => u != targetUid).isEmpty) {
    throw const AdminActionDenied('This is the last Super Admin — make someone else Super Admin first.');
  }
}

void _requireSuperAdmin(AdminActor actor) {
  if (!isSuperAdmin(actor.data)) throw const AdminActionDenied('Only a Super Admin can do this.');
}

void _requireCanManage(AdminActor actor, Map<String, dynamic> target) {
  if (!canManageUser(actor.data, target)) {
    throw const AdminActionDenied('Only a Super Admin can change an admin or owner account.');
  }
}

// Role change: Super Admin only (any role, including admin / owner).
// Leaving admin / owner also removes Super Admin. Never your own role.
Future<void> changeUserRole({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String targetUid,
  required String newRole,
}) async {
  _requireSuperAdmin(actor);
  if (targetUid == actor.uid) throw const AdminActionDenied('You cannot change your own role.');
  if (!kAllUserRoles.contains(newRole)) throw AdminActionDenied('Unknown role "$newRole".');
  final target = await _target(db, targetUid);
  final oldRole = (target['role'] ?? '').toString();
  if (oldRole == newRole) return;
  final losesSuper = isSuperAdmin(target) && !isAdminOrOwnerRole(newRole);
  if (losesSuper) await _guardLastSuperAdmin(db, targetUid, target);
  final ref = db.collection('users').doc(targetUid);
  final batch = db.batch();
  batch.update(ref, {
    'role': newRole,
    if (losesSuper) 'isSuperAdmin': false,
    'updatedAt': FieldValue.serverTimestamp(),
    'updatedBy': actor.uid,
  });
  batch.set(ref.collection('events').doc(),
      _event(AdminAuditAction.roleChanged, actor, field: 'role', oldValue: oldRole, newValue: newRole));
  if (losesSuper) {
    batch.set(ref.collection('events').doc(),
        _event(AdminAuditAction.superAdminRevoked, actor, field: 'isSuperAdmin', oldValue: true, newValue: false));
  }
  await batch.commit();
}

// Grant / revoke Super Admin: Super Admin only; only on admin / owner
// accounts; never revoke yourself; never the last one.
Future<void> setSuperAdmin({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String targetUid,
  required bool grant,
}) async {
  _requireSuperAdmin(actor);
  final target = await _target(db, targetUid);
  if (grant) {
    if (!isAdminOrOwnerRole(target['role'])) {
      throw const AdminActionDenied('Only an admin or owner account can be Super Admin.');
    }
    if (isSuperAdmin(target)) return;
  } else {
    if (targetUid == actor.uid) throw const AdminActionDenied('You cannot remove your own Super Admin.');
    if (!isSuperAdmin(target)) return;
    await _guardLastSuperAdmin(db, targetUid, target);
  }
  final ref = db.collection('users').doc(targetUid);
  final batch = db.batch();
  batch.update(ref, {'isSuperAdmin': grant, 'updatedAt': FieldValue.serverTimestamp(), 'updatedBy': actor.uid});
  batch.set(
    ref.collection('events').doc(),
    _event(grant ? AdminAuditAction.superAdminGranted : AdminAuditAction.superAdminRevoked, actor,
        field: 'isSuperAdmin', oldValue: !grant, newValue: grant),
  );
  await batch.commit();
}

// Disable / re-enable (users/{uid}.disabled — AuthGate signs a disabled
// account out). Admin rows: Super Admin only. Never yourself; never the
// last Super Admin.
Future<void> setUserDisabled({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String targetUid,
  required bool disabled,
}) async {
  if (targetUid == actor.uid) throw const AdminActionDenied('You cannot disable your own account.');
  final target = await _target(db, targetUid);
  _requireCanManage(actor, target);
  if (isUserDisabled(target) == disabled) return;
  if (disabled) await _guardLastSuperAdmin(db, targetUid, target);
  final ref = db.collection('users').doc(targetUid);
  final batch = db.batch();
  batch.update(ref, {'disabled': disabled, 'updatedAt': FieldValue.serverTimestamp(), 'updatedBy': actor.uid});
  batch.set(ref.collection('events').doc(),
      _event(AdminAuditAction.userDisabled, actor, field: 'disabled', oldValue: !disabled, newValue: disabled));
  await batch.commit();
}

// Manual entry switch (Manage Users): admin / owner only, supervisors
// only. Same batch: the user field + a MANUAL_ENTRY_CHANGED event.
Future<void> setManualEntryAllowed({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String targetUid,
  required bool allowed,
}) async {
  if (!isAdminOrOwnerRole(actor.data?['role'])) {
    throw const AdminActionDenied('Only an admin or owner can change manual entry.');
  }
  final target = await _target(db, targetUid);
  if (target['role'] != 'supervisor') {
    throw const AdminActionDenied('Manual entry applies to supervisors only.');
  }
  final old = manualEntryAllowed(target);
  if (old == allowed && target.containsKey('manualEntryAllowed')) return;
  final ref = db.collection('users').doc(targetUid);
  final batch = db.batch();
  batch.update(ref, {'manualEntryAllowed': allowed, 'updatedAt': FieldValue.serverTimestamp(), 'updatedBy': actor.uid});
  batch.set(ref.collection('events').doc(),
      _event(AdminAuditAction.manualEntryChanged, actor, field: 'manualEntryAllowed', oldValue: old, newValue: allowed));
  await batch.commit();
}

// Automatic bill number switch (Manage Users), per supervisor:
// users/{uid}.autoBillNumber (missing = false). Admin / owner only,
// supervisors only. Same batch: the field + an AUTO_BILL_NUMBER_CHANGED
// event.
Future<void> setAutoBillNumberForUser({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String targetUid,
  required bool on,
}) async {
  if (!isAdminOrOwnerRole(actor.data?['role'])) {
    throw const AdminActionDenied('Only an admin or owner can change the automatic bill number.');
  }
  final target = await _target(db, targetUid);
  if (target['role'] != 'supervisor') {
    throw const AdminActionDenied('The automatic bill number applies to supervisors only.');
  }
  final old = target['autoBillNumber'] == true;
  if (old == on && target.containsKey('autoBillNumber')) return;
  final ref = db.collection('users').doc(targetUid);
  final batch = db.batch();
  batch.update(ref, {'autoBillNumber': on, 'updatedAt': FieldValue.serverTimestamp(), 'updatedBy': actor.uid});
  batch.set(ref.collection('events').doc(),
      _event(AdminAuditAction.autoBillNumberChanged, actor, field: 'autoBillNumber', oldValue: old, newValue: on));
  await batch.commit();
}

// Delete the users/{uid} doc (as Manage Users always did — the Firebase
// Auth account itself can't be deleted from the app). The audit event is
// written first in the same batch and stays (append-only).
Future<void> deleteUserAccount({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String targetUid,
}) async {
  if (targetUid == actor.uid) throw const AdminActionDenied('You cannot delete your own account.');
  final target = await _target(db, targetUid);
  _requireCanManage(actor, target);
  await _guardLastSuperAdmin(db, targetUid, target);
  final ref = db.collection('users').doc(targetUid);
  final batch = db.batch();
  batch.set(ref.collection('events').doc(), userDeletedEvent(actor, target));
  batch.delete(ref);
  await batch.commit();
}

// After Add User created an admin / owner account.
Future<void> recordAdminCreated({
  required FirebaseFirestore db,
  required AdminActor actor,
  required String newUid,
  required String role,
}) =>
    db.collection('users').doc(newUid).collection('events').add(
          _event(AdminAuditAction.adminCreated, actor, field: 'role', oldValue: null, newValue: role),
        );

// ---- UI pieces ----

class SuperAdminChip extends StatelessWidget {
  final bool dense;
  const SuperAdminChip({super.key, this.dense = false});
  @override
  Widget build(BuildContext context) => Container(
        padding: EdgeInsets.symmetric(horizontal: dense ? 6 : 8, vertical: 2),
        decoration: BoxDecoration(
          color: const Color(0xFFFFF4DD),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0xFFB45309).withValues(alpha: 0.5)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.verified_user, size: dense ? 12 : 14, color: const Color(0xFFB45309)),
            const SizedBox(width: 4),
            // Shrinks (ellipsis) in a narrow name column instead of overflowing.
            Flexible(
              child: Text(
                'Super Admin',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: const Color(0xFFB45309), fontSize: dense ? 10.5 : 12, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
      );
}

// "Are you sure?" naming the target. True when confirmed.
Future<bool> confirmAdminAction(BuildContext context,
    {required String title, required String message, required String confirmLabel, bool danger = true}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const ValueKey('admin-action-confirm'),
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('CANCEL')),
        FilledButton(
          key: const ValueKey('admin-action-confirm-yes'),
          style: danger ? FilledButton.styleFrom(backgroundColor: Colors.red[700]) : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return ok == true;
}

// Role picker for a Super Admin. Returns the chosen role or null.
Future<String?> pickNewRole(BuildContext context, {required String targetName, required String currentRole}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => SimpleDialog(
      key: const ValueKey('change-role-dialog'),
      title: Text('Change role — $targetName'),
      children: [
        for (final r in kAllUserRoles)
          SimpleDialogOption(
            key: ValueKey('change-role-$r'),
            onPressed: r == currentRole ? null : () => Navigator.pop(ctx, r),
            child: Row(
              children: [
                Icon(r == currentRole ? Icons.radio_button_checked : Icons.radio_button_off, size: 18),
                const SizedBox(width: 10),
                Flexible(child: Text(kRoleLabels[r] ?? r)),
              ],
            ),
          ),
      ],
    ),
  );
}
