import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../application/family_providers.dart';
import '../data/family_repository.dart';
import '../domain/family.dart' show ParentPinVerification;
import '../application/auth_providers.dart';

Future<void> enterParentMode(
  BuildContext context,
  WidgetRef ref,
  String familyId, {
  String? familyName,
  bool Function()? isCurrent,
  ValueChanged<ParentPinVerification>? onAuthorized,
}) async {
  if (ref.read(signingOutProvider)) return;
  final navigator = Navigator.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final repository = ref.read(familyRepositoryProvider);
  final owner = ref.read(authAccountIdProvider);
  String? sessionId() {
    if (repository is! SupabaseFamilyRepository) return null;
    final token = repository.currentSession?.accessToken;
    return token == null
        ? null
        : decodeJwt(token).payload.claims['session_id'] as String?;
  }

  final session = sessionId();
  bool sameSession() =>
      navigator.mounted &&
      !container.read(signingOutProvider) &&
      container.read(authAccountIdProvider) == owner &&
      sessionId() == session;
  final revision = ref.read(parentAuthorizationRevisionProvider);
  final previousFamily = ref.read(parentFamilyIdProvider);
  final previousDeadline = ref.read(parentAuthorizedUntilProvider);
  bool current() =>
      context.mounted &&
      (isCurrent?.call() ?? true) &&
      sameSession() &&
      ref.read(parentFamilyIdProvider) == previousFamily &&
      ref.read(parentAuthorizedUntilProvider) == previousDeadline &&
      ref.read(parentAuthorizationRevisionProvider) == revision;
  Future<void> releaseDiscarded(ParentPinVerification grant) async {
    final until = grant.serverAuthorizedUntil;
    if (!grant.verified || until == null || owner == null || !sameSession()) {
      return;
    }
    // A receipt for a dismissed prompt may arrive after a newer PIN. The RPC
    // matches the server expiry as well as the original user, session and family.
    try {
      await repository
          .releaseParentAuthorization(
            familyId: familyId,
            serverAuthorizedUntil: until,
          )
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // Never grant local access on an unconfirmed or outdated verification.
    }
  }

  var enteredPin = '';
  final pin = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('输入家长 PIN'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (familyName != null) Text('家庭：$familyName'),
            TextField(
              onChanged: (value) => enteredPin = value,
              keyboardType: TextInputType.number,
              obscureText: true,
              maxLength: 6,
              decoration: const InputDecoration(labelText: '4 至 6 位数字'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, enteredPin),
          child: const Text('验证'),
        ),
      ],
    ),
  );
  if (pin == null || pin.isEmpty || !current()) return;

  try {
    final result = await repository.verifyParentPin(
      familyId: familyId,
      pin: pin,
    );
    if (!context.mounted || !current()) {
      await releaseDiscarded(result);
      return;
    }
    if (result.verified) {
      if (!(result.authorizedUntil?.isAfter(
            ref.read(parentAuthorizationNowProvider)(),
          ) ??
          false)) {
        await releaseDiscarded(result);
        throw StateError('家长授权未生效或已过期，请重新验证');
      }
      ref.read(parentAuthorizedUntilProvider.notifier).state =
          result.authorizedUntil;
      ref.read(parentFamilyIdProvider.notifier).state = familyId;
      ref.read(parentModeProvider.notifier).state = true;
      onAuthorized?.call(result);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已进入家长模式')));
    } else {
      final message = result.retryAt == null
          ? 'PIN 错误，还可尝试 ${result.remainingAttempts} 次'
          : '尝试次数过多，请稍后再试';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  } catch (error) {
    if (!context.mounted || !current()) return;
    if (error is PostgrestException &&
        error.message == 'Parent PIN is not configured' &&
        RegExp(r'^\d{4,6}$').hasMatch(pin)) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('首次设置家长 PIN'),
          content: const Text('此家庭尚未设置 PIN。是否将刚输入的数字设为家长 PIN？仅家庭管理员可设置。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认设置'),
            ),
          ],
        ),
      );
      if (confirmed != true || !current()) return;
      try {
        await ref
            .read(familyRepositoryProvider)
            .setParentPin(familyId: familyId, pin: pin);
        if (!current()) return;
        final verified = await repository.verifyParentPin(
          familyId: familyId,
          pin: pin,
        );
        if (!current()) {
          await releaseDiscarded(verified);
          return;
        }
        if (!verified.verified ||
            !(verified.authorizedUntil?.isAfter(
                  ref.read(parentAuthorizationNowProvider)(),
                ) ??
                false)) {
          await releaseDiscarded(verified);
          throw StateError('服务端未授予家长授权');
        }
        ref.read(parentAuthorizedUntilProvider.notifier).state =
            verified.authorizedUntil;
        ref.read(parentFamilyIdProvider.notifier).state = familyId;
        ref.read(parentModeProvider.notifier).state = true;
        onAuthorized?.call(verified);
      } catch (setupError) {
        if (context.mounted && current()) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('设置失败：$setupError')));
        }
      }
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('验证失败：$error')));
  }
}
