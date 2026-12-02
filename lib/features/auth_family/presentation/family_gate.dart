import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' hide Family;
import '../../../core/offline/network_failure.dart';
import 'parent_mode_prompt.dart';
import 'app_sign_out.dart';
import 'entry_recovery_screen.dart';
import 'getting_started_screen.dart';
import '../../tasks/application/task_providers.dart';

import '../../home/presentation/home_screen.dart';
import '../application/family_providers.dart';
import '../application/family_access_provider.dart';
import '../application/auth_providers.dart';
import '../domain/family.dart' show Family;
import '../data/offline_family_repository.dart';
import 'family_management_screen.dart';
import 'family_onboarding_screen.dart';
import '../../tasks/presentation/task_management_screen.dart';
import '../../tasks/presentation/reminder_coordinator.dart';
import '../../tasks/data/notification_scheduler.dart';

class FamilyGate extends ConsumerStatefulWidget {
  const FamilyGate({super.key});

  @override
  ConsumerState<FamilyGate> createState() => _FamilyGateState();
}

class _FamilyGateState extends ConsumerState<FamilyGate> {
  bool _switchingChild = false;
  bool _openingSettings = false;
  bool _checkingInvitations = false;

  Future<void> _checkInvitations() async {
    if (_checkingInvitations || ref.read(signingOutProvider)) return;
    final auth = ref.read(authRepositoryProvider);
    final owner = auth.currentSession?.userId;
    final directory = ref.read(familiesProvider).asData?.value;
    if (owner == null || directory == null) return;
    final previous = directory.map((family) => family.id).toSet();
    final repository = ref.read(familyRepositoryProvider);
    bool current() =>
        mounted &&
        !ref.read(signingOutProvider) &&
        identical(ref.read(authRepositoryProvider), auth) &&
        auth.currentSession?.userId == owner &&
        identical(ref.read(familyRepositoryProvider), repository);

    // An invitation can add an older family ahead of the child on screen.
    final firstChild = directory
        .expand((family) => family.children)
        .firstOrNull;
    if (ref.read(selectedChildIdProvider) == null && firstChild != null) {
      ref.read(selectedChildIdProvider.notifier).state = firstChild.id;
    }
    setState(() => _checkingInvitations = true);
    try {
      final checked = repository is OfflineFamilyRepository
          ? await repository.loadFamilies(requireOnline: true)
          : await repository.loadFamilies();
      if (!current()) return;
      final fresh = checked.map((family) => family.id).toSet();
      final changed =
          previous.length != fresh.length || !previous.containsAll(fresh);
      // Publish membership changes through the usual directory and revocation checks.
      // An offline check leaves the existing directory and any form on screen.
      final visible = changed
          ? await ref.refresh(familiesProvider.future)
          : checked;
      if (!mounted || !current()) return;
      final added = visible
          .where((family) => !previous.contains(family.id))
          .length;
      final message = added == 0
          ? '已检查，当前邮箱没有新的家庭邀请。'
          : '已加入 $added 个家庭，家庭列表已更新。';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    } catch (error) {
      if (!mounted || !current()) return;
      final offline = isNetworkFailure(error);
      if (!offline) ref.invalidate(familiesProvider);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            offline ? '暂时无法检查家庭邀请，请联网后重试。' : '暂时无法检查家庭邀请，请重新确认家庭访问权限。',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _checkingInvitations = false);
    }
  }

  Future<bool> _clearNotifications() async {
    try {
      await ref.read(notificationSchedulerProvider).setScope(null);
      return mounted;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('清除旧提醒失败，请重试。')));
      }
      return false;
    }
  }

  Future<bool> _exitParentMode() => exitParentMode(context);

  Future<void> _selectChild(String id) async {
    if (_switchingChild) return;
    setState(() => _switchingChild = true);
    try {
      if (!await _exitParentMode() || !mounted) return;
      final revision = ref.read(parentAuthorizationRevisionProvider);
      if (!await _clearNotifications() ||
          !mounted ||
          ref.read(parentAuthorizationRevisionProvider) != revision) {
        return;
      }
      final families = ref.read(familiesProvider).valueOrNull;
      if (families != null &&
          families.any(
            (family) => family.children.any((child) => child.id == id),
          )) {
        ref.read(selectedChildIdProvider.notifier).state = id;
      }
    } finally {
      if (mounted) setState(() => _switchingChild = false);
    }
  }

  Future<void> _manageFamily({
    String? target,
    String? homeChild,
    String? homeFamily,
  }) async {
    if (_openingSettings) return;
    _openingSettings = true;
    try {
      final auth = ref.read(authRepositoryProvider);
      final owner = auth.currentSession?.userId;
      bool sameAccount() =>
          mounted &&
          owner != null &&
          !ref.read(signingOutProvider) &&
          identical(ref.read(authRepositoryProvider), auth) &&
          auth.currentSession?.userId == owner;
      Family? visibleFamily(String id) => sameAccount()
          ? ref
                .read(familiesProvider)
                .asData
                ?.value
                .where((f) => f.id == id)
                .firstOrNull
          : null;
      final families = ref.read(familiesProvider).asData?.value;
      if (families == null || families.isEmpty || !sameAccount()) return;
      final id =
          target ??
          (families.length == 1
              ? families.single.id
              : await showDialog<String>(
                  context: context,
                  builder: (_) => const _ManageFamilyPicker(),
                ));
      if (id == null) return;
      final family = visibleFamily(id);
      if (family == null) return;
      final managingOther = homeFamily != null && homeFamily != id;
      if (managingOther && ref.read(selectedChildIdProvider) == null) {
        // Adding the first child to an earlier family may change directory order.
        ref.read(selectedChildIdProvider.notifier).state = homeChild;
      }
      final previous = ref.read(parentFamilyIdProvider);
      if (previous != null && previous != id) {
        if (!await _exitParentMode() || visibleFamily(id) == null) return;
      }
      if (ref.read(activeParentFamilyProvider) != id) {
        if (!mounted) return;
        await enterParentMode(
          context,
          ref,
          id,
          familyName: families.length > 1 ? family.name : null,
          isCurrent: () => visibleFamily(id) != null,
        );
      }
      if (!mounted ||
          visibleFamily(id) == null ||
          ref.read(activeParentFamilyProvider) != id) {
        return;
      }
      try {
        await Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => FamilyManagementScreen(familyId: id),
          ),
        );
      } finally {
        if (managingOther &&
            sameAccount() &&
            ref.read(parentFamilyIdProvider) == id) {
          await _exitParentMode();
        }
      }
    } finally {
      _openingSettings = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(familiesProvider, (_, next) {
      if (next.isLoading) return;
      final families = next.asData?.value;
      if (families == null) return;
      final children = families.expand((family) => family.children);
      if (children.isEmpty) return;
      final selected = ref.read(selectedChildIdProvider);
      final child = children.firstWhere(
        (child) => child.id == selected,
        orElse: () => children.first,
      );
      // Permission and deletion checks have completed. Start the same providers
      // consumed by the home widgets before laying out their first frame.
      ref.read(tasksProvider(child.id));
      ref.read(walletProvider(child.id));
      ref.read(familyTodayProvider(child.id));
    });
    ref.listen(familyAccessChangesProvider, (_, next) {
      final change = next.valueOrNull;
      if (change == null ||
          ref.read(authRepositoryProvider).currentSession?.userId !=
              change.owner) {
        return;
      }
      final families = ref.read(familiesProvider).valueOrNull;
      final children = families?.expand((family) => family.children).toList();
      final selected =
          ref.read(selectedChildIdProvider) ??
          (children == null || children.isEmpty ? null : children.first.id);
      final parent = ref.read(parentFamilyIdProvider) == change.familyId;
      if (parent) clearLocalParentAuthorization(ref);
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      for (final child in change.childIds) {
        ref.invalidate(tasksProvider(child));
        ref.invalidate(walletProvider(child));
        ref.invalidate(familyTodayProvider(child));
      }
      final selectedWasRevoked = change.childIds.contains(selected);
      if (selectedWasRevoked) {
        ref.read(selectedChildIdProvider.notifier).state = null;
      }
      if (selectedWasRevoked || parent) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted &&
              ref.read(authRepositoryProvider).currentSession?.userId ==
                  change.owner) {
            Navigator.of(context).popUntil((route) => route.isFirst);
          }
        });
      }
      ref.invalidate(familiesProvider);
    });
    ref.listen(remotelyDeletedChildProvider, (_, next) {
      final deleted = next.valueOrNull;
      if (deleted == null) return;
      final children = ref
          .read(familiesProvider)
          .valueOrNull
          ?.expand((family) => family.children)
          .toList();
      final current =
          ref.read(selectedChildIdProvider) ??
          (children == null || children.isEmpty ? null : children.first.id);
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      cancelDeletedChildReminders(
        ref.read(notificationSchedulerProvider),
        deleted,
        familyId: children
            ?.where((child) => child.id == deleted)
            .firstOrNull
            ?.familyId,
        homeChildId: current,
      ).catchError((Object error) {
        if (context.mounted) {
          ref.read(notificationErrorProvider.notifier).state =
              '清除已删除孩子的提醒失败：$error';
        }
      });
      if (current == deleted || current == null) {
        ref.read(selectedChildIdProvider.notifier).state = null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) {
            Navigator.of(context).popUntil((route) => route.isFirst);
          }
        });
      }
      ref.invalidate(familiesProvider);
    });
    return ref
        .watch(familiesProvider)
        .when(
          data: (families) {
            if (families.isEmpty) {
              return FamilyOnboardingScreen(
                onCheckInvitations: _checkInvitations,
                checkingInvitations: _checkingInvitations,
              );
            }
            final children = families
                .expand((family) => family.children)
                .toList();
            if (children.isEmpty) {
              return Scaffold(
                appBar: AppBar(title: const Text('家庭设置')),
                body: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    const Text('家庭中暂无孩子。验证家长 PIN 后可以添加孩子或查看删除记录。'),
                    for (final family in families)
                      ListTile(
                        title: Text(family.name),
                        trailing: FilledButton(
                          child: const Text('管理家庭'),
                          onPressed: () => _manageFamily(target: family.id),
                        ),
                      ),
                    TextButton(
                      onPressed: _checkingInvitations
                          ? null
                          : _checkInvitations,
                      child: Text(_checkingInvitations ? '正在检查邀请…' : '检查家庭邀请'),
                    ),
                    const AppSignOutButton(),
                  ],
                ),
              );
            }
            final selectedId = ref.watch(selectedChildIdProvider);
            final parentFamilyId = ref.watch(activeParentFamilyProvider);
            final child = children.firstWhere(
              (item) => item.id == selectedId,
              orElse: () => children.first,
            );
            final isParentMode = parentFamilyId == child.familyId;
            final familyTimezone = families
                .firstWhere((f) => f.id == child.familyId)
                .timezone;
            // A sync snapshot may discover a setting changed on another phone.
            // Reload the family record instead of retaining its older cached zone.
            ref.listen(taskFamilyTimezoneProvider(child.id), (_, next) {
              final confirmed = next.valueOrNull;
              if (confirmed != null && confirmed != familyTimezone) {
                ref.invalidate(familiesProvider);
              }
            });
            if (_switchingChild) {
              return Scaffold(
                body: Center(
                  child: Semantics(
                    liveRegion: true,
                    child: const Text('正在切换孩子…'),
                  ),
                ),
              );
            }
            return ReminderCoordinator(
              childId: child.id,
              familyId: child.familyId,
              familyTimezone: familyTimezone,
              child: HomeScreen(
                checkingInvitations: _checkingInvitations,
                childNickname: child.nickname,
                children: children,
                families: families,
                selectedChildId: child.id,
                onChildSelected: _selectChild,
                onGettingStarted: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => GettingStartedScreen(
                      childId: child.id,
                      familyId: child.familyId,
                    ),
                  ),
                ),
                onManageFamily: () => _manageFamily(
                  homeChild: child.id,
                  homeFamily: child.familyId,
                ),
                onManageTasks: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => TaskManagementScreen(
                        childId: child.id,
                        childNickname: child.nickname,
                        familyId: child.familyId,
                        isParentMode: isParentMode,
                      ),
                    ),
                  );
                  if (!context.mounted) return;
                  ref.invalidate(tasksProvider(child.id));
                  ref.invalidate(walletProvider(child.id));
                },
                isParentMode: isParentMode,
                onParentMode: () {
                  if (isParentMode) {
                    _exitParentMode();
                  } else {
                    enterParentMode(context, ref, child.familyId);
                  }
                },
                onSignOut: () => signOutOfApp(context, ref),
                onCheckInvitations: _checkInvitations,
              ),
            );
          },
          loading: () => const Scaffold(
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 24),
                  AppSignOutButton(),
                ],
              ),
            ),
          ),
          error: (error, stackTrace) => EntryRecoveryScreen(
            check: EntryCheck.family,
            error: error,
            retrying: ref.watch(familiesProvider).isLoading,
            onRetry: () => ref.invalidate(familiesProvider),
          ),
        );
  }
}

class _ManageFamilyPicker extends ConsumerWidget {
  const _ManageFamilyPicker();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final directory = ref.watch(familiesProvider);
    return SimpleDialog(
      title: const Text('选择要管理的家庭'),
      children: [
        if (directory.asData case final data?)
          for (final family in data.value)
            ListTile(
              title: Text(family.name),
              subtitle: Text(
                family.children.isEmpty
                    ? '暂无孩子'
                    : '${family.children.length} 位孩子',
              ),
              onTap: () => Navigator.pop(context, family.id),
            )
        else if (directory.isLoading)
          const LinearProgressIndicator()
        else
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('暂时无法读取家庭，请返回后重试。'),
          ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
