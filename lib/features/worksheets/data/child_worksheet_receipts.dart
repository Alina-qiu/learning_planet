import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../../core/offline/offline_store.dart';
import '../../tasks/application/task_providers.dart';
import '../../tasks/data/offline_task_repository.dart';

typedef ChildWorksheetScope = ({String owner, String family, String child});

class ChildWorksheetRequest {
  ChildWorksheetRequest(List<String> ids)
    : key = const Uuid().v4(),
      questionIds = List.unmodifiable(ids);

  ChildWorksheetRequest._restore(this.key, List<String> ids, bool acknowledged)
    : questionIds = List.unmodifiable(ids),
      saved = true,
      jobId = acknowledged ? key : null;

  final String key;
  final List<String> questionIds;
  String? jobId;
  bool saved = false, unavailable = false;
  Future<void>? _saving;
}

final childWorksheetReceiptsProvider = Provider<ChildWorksheetReceipts?>((ref) {
  final tasks = ref.watch(taskRepositoryProvider);
  return tasks is OfflineTaskRepository
      ? ChildWorksheetReceipts(tasks.store)
      : null;
});

final latestChildWorksheetProvider = FutureProvider.autoDispose
    .family<ChildWorksheetRequest?, ChildWorksheetScope>((ref, scope) async {
      return ref.watch(childWorksheetReceiptsProvider)?.latest(scope);
    });

class ChildWorksheetReceipts {
  ChildWorksheetReceipts(this._store);
  final OfflineStore _store;

  String _key(ChildWorksheetScope scope) =>
      'child-worksheet:${scope.family}:${scope.child}';

  Future<ChildWorksheetRequest?> latest(ChildWorksheetScope scope) async {
    final data = await _store.read(scope.owner, _key(scope));
    if (data == null ||
        data['family_id'] != scope.family ||
        data['child_id'] != scope.child) {
      return null;
    }
    return ChildWorksheetRequest._restore(
      data['request_id'] as String,
      (data['question_ids'] as List).cast<String>(),
      data['acknowledged'] == true,
    );
  }

  Future<void> start(ChildWorksheetScope scope, ChildWorksheetRequest request) {
    if (request.saved) return Future.value();
    return request._saving ??= _store
        .write(scope.owner, _key(scope), {
          'family_id': scope.family,
          'child_id': scope.child,
          'request_id': request.key,
          'question_ids': request.questionIds,
          'acknowledged': false,
        })
        .then<void>((_) => request.saved = true)
        .whenComplete(() => request._saving = null);
  }

  // A late reply from a previous page must never replace a more recent intent.
  Future<void> acknowledge(
    ChildWorksheetScope scope,
    ChildWorksheetRequest request,
  ) => _store.transaction(() async {
    final key = _key(scope);
    final data = await _store.read(scope.owner, key);
    if (data?['request_id'] == request.key && data?['acknowledged'] != true) {
      await _store.write(scope.owner, key, {...data!, 'acknowledged': true});
    }
  });

  Future<void> forget(
    ChildWorksheetScope scope,
    ChildWorksheetRequest request,
  ) => _store.transaction(() async {
    final key = _key(scope);
    if ((await _store.read(scope.owner, key))?['request_id'] == request.key) {
      await _store.remove(scope.owner, key);
    }
  });
}
