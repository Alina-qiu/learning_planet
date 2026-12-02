import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../application/auth_providers.dart';
import '../data/family_repository.dart';
import '../domain/family.dart' show ParentPinVerification;
import '../application/family_providers.dart';
import '../../tasks/data/notification_scheduler.dart';

void clearLocalParentAuthorization(WidgetRef ref) => _clearParentAuthorization(
  ProviderScope.containerOf(ref.context, listen: false),
);

void _clearParentAuthorization(ProviderContainer ref) {
  ref.read(parentAuthorizationRevisionProvider.notifier).state++;
  ref.read(parentModeProvider.notifier).state = false;
  ref.read(parentFamilyIdProvider.notifier).state = null;
  ref.read(parentAuthorizedUntilProvider.notifier).state = null;
}

Future<bool> exitParentMode(
  BuildContext context, {
  Future<void> Function(FamilyRepository)? revoke,
}) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final wasInParentMode = ref.read(parentModeProvider);
  _clearParentAuthorization(ref);
  final revision = ref.read(parentAuthorizationRevisionProvider);
  final repository = ref.read(familyRepositoryProvider);
  try {
    final operation = revoke == null
        ? repository.revokeParentAuthorization()
        : revoke(repository);
    await operation.timeout(const Duration(seconds: 3));
  } catch (_) {
    if (context.mounted && wasInParentMode) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('本机已退出家长模式。再次进入时请联网验证 PIN。')),
      );
    }
  }
  return context.mounted &&
      ref.read(parentAuthorizationRevisionProvider) == revision;
}

/// Return just the PIN grant obtained by an operation on a child's screen.
Future<void> releaseTemporaryParentMode(
  NavigatorState navigator,
  ProviderContainer container, {
  required String owner,
  required String familyId,
  required int revision,
  required ParentPinVerification? grant,
}) async {
  if (grant == null ||
      !navigator.mounted ||
      container.read(signingOutProvider) ||
      container.read(authAccountIdProvider) != owner ||
      container.read(parentFamilyIdProvider) != familyId ||
      container.read(parentAuthorizationRevisionProvider) != revision ||
      container.read(parentAuthorizedUntilProvider) != grant.authorizedUntil) {
    return;
  }
  await exitParentMode(
    navigator.context,
    revoke: (repository) async {
      final until = grant.serverAuthorizedUntil;
      if (until != null) {
        await repository.releaseParentAuthorization(
          familyId: familyId,
          serverAuthorizedUntil: until,
        );
      }
    },
  );
}

/// Every exit entry uses the same local cleanup and error handling. Logout does
/// not erase account-scoped offline commands; signing in again can sync them.
Future<void> signOutOfApp(BuildContext context, WidgetRef ref) async {
  final busy = ref.read(signingOutProvider.notifier);
  if (busy.state) return;
  final repository = ref.read(authRepositoryProvider);
  final owner = repository.currentSession?.userId;
  final scheduler = ref.read(notificationSchedulerProvider);
  busy.state = true;
  clearLocalParentAuthorization(ref);
  try {
    await scheduler.setScope(null);
    if (!context.mounted || repository.currentSession?.userId != owner) return;
    await repository.signOut();
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('退出未完成，本机家长权限已关闭。请重试。')));
    }
  } finally {
    if (busy.mounted) busy.state = false;
  }
}

class AppSignOutButton extends ConsumerWidget {
  const AppSignOutButton({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) => TextButton(
    onPressed: ref.watch(signingOutProvider)
        ? null
        : () => signOutOfApp(context, ref),
    child: Text(ref.watch(signingOutProvider) ? '正在退出…' : '退出登录'),
  );
}
