import 'package:uuid/uuid.dart';
import '../../../core/offline/offline_store.dart';

class ScheduleCreation {
  const ScheduleCreation(this.owner, this.child, this.requestId, this.config);
  final String owner, child, requestId;
  final Map<String, dynamic> config;
}

/// A single unresolved create per account and child. Keep it until the server
/// returns a definite result, including across process restarts.
class ScheduleCreationStore {
  ScheduleCreationStore(this.store, this.currentOwner);
  final OfflineStore store;
  final String? Function() currentOwner;

  String _key(String child) => 'schedule-creation:$child';

  void checkOwner(String owner) {
    if (currentOwner() != owner) throw StateError('账号已变化，请重新打开计划');
  }

  Future<ScheduleCreation?> pending(
    String owner,
    String child, {
    String? familyId,
  }) async {
    checkOwner(owner);
    final row = await store.read(owner, _key(child));
    checkOwner(owner);
    if (row == null || (familyId != null && row['family_id'] != familyId)) {
      return null;
    }
    return ScheduleCreation(
      owner,
      child,
      row['request_id'] as String,
      Map<String, dynamic>.from(row['config'] as Map),
    );
  }

  Future<ScheduleCreation> prepare(
    String owner,
    String child,
    String? family,
    Map<String, dynamic> config,
  ) => store.transaction(() async {
    if (await pending(owner, child) != null) {
      throw StateError('还有一项创建结果待核对，请先重试原申请。');
    }
    final id = const Uuid().v4();
    await store.write(owner, _key(child), {
      'child_id': child,
      'family_id': family,
      'request_id': id,
      'config': config,
    });
    checkOwner(owner);
    return ScheduleCreation(owner, child, id, config);
  });

  Future<void> finish(ScheduleCreation request) => store.transaction(() async {
    final saved = await pending(request.owner, request.child);
    if (saved?.requestId == request.requestId) {
      await store.remove(request.owner, _key(request.child));
    }
    checkOwner(request.owner);
  });
}
