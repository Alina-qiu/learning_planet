import 'dart:typed_data';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../../tasks/application/task_providers.dart';
import '../../tasks/data/offline_task_repository.dart';

abstract interface class WorksheetRepository {
  Future<void> create(
    String child,
    List<String> ids,
    Map<String, dynamic> config,
    String key,
  );
  Future<void> generate(String id);
  Future<WorksheetCleanupResult> cleanup(
    String child,
    String id, {
    String? requestId,
    void Function()? checkAccess,
  });
  Future<List<Map<String, dynamic>>> history(String child);
  Future<Uint8List> download(String id, String child);
}

enum WorksheetCleanupResult {
  queued,
  running,
  completed,
  otherParent,
  relatedCleanup,
}

final worksheetRepositoryProvider = Provider<WorksheetRepository>((ref) {
  final client = taskSupabaseClient(ref.watch(taskRepositoryProvider));
  if (client == null) throw StateError('请配置 Supabase');
  return SupabaseWorksheetRepository(client);
});
final worksheetHistoryProvider = FutureProvider.autoDispose
    .family<List<Map<String, dynamic>>, String>(
      (ref, child) => ref.watch(worksheetRepositoryProvider).history(child),
    );
final worksheetBytesProvider = FutureProvider.autoDispose
    .family<Uint8List, ({String job, String child, ParentChildAccess access})>(
      (ref, file) =>
          ref.watch(worksheetRepositoryProvider).download(file.job, file.child),
    );

class WorksheetFileUnavailable extends StateError {
  WorksheetFileUnavailable(super.message);
}

bool isWorksheetFileUnavailable(Object error) =>
    error is WorksheetFileUnavailable ||
    (error is PostgrestException &&
        const {
          '42501',
          'PGRST116',
          'PGRST301',
          'PGRST302',
          'PGRST303',
        }.contains(error.code)) ||
    (error is StorageException &&
        const {'401', '403', '404'}.contains(error.statusCode));

void verifyWorksheetBytes(
  Uint8List bytes,
  int expectedSize,
  String expectedHash,
) {
  if (bytes.length < 5 ||
      bytes.length > 20971520 ||
      bytes.length != expectedSize ||
      String.fromCharCodes(bytes.take(5)) != '%PDF-' ||
      sha256.convert(bytes).toString() != expectedHash) {
    throw StateError('PDF 文件完整性校验失败，请重新下载，禁止打印或分享损坏文件');
  }
}

class SupabaseWorksheetRepository implements WorksheetRepository {
  SupabaseWorksheetRepository(this.client);
  final SupabaseClient client;
  @override
  Future<WorksheetCleanupResult> cleanup(
    String child,
    String id, {
    String? requestId,
    void Function()? checkAccess,
  }) async {
    final owner = client.auth.currentUser?.id;
    if (owner == null) throw StateError('请先登录');
    void verifyAccess() {
      if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
      checkAccess?.call();
    }

    verifyAccess();
    String? receipt;
    if (requestId != null) {
      receipt = await client
          .rpc<String>(
            'request_worksheet_cleanup',
            params: {
              'target_worksheet_id': id,
              'request_id': requestId,
              'confirmation': '永久删除',
            },
          )
          .timeout(const Duration(seconds: 15));
      verifyAccess();
    }
    // A worksheet can already belong to another parent's or a wider cleanup.
    // Recover by its persisted scope before deciding whether to run the worker.
    var query = client
        .from('cleanup_jobs')
        .select('id,child_id,scope,owner_id,worksheet_ids,status')
        .eq('child_id', child)
        .contains('worksheet_ids', [id]);
    if (receipt != null) query = query.eq('id', receipt);
    final rows = await query
        .order('created_at', ascending: false)
        .order('id', ascending: false)
        .limit(1)
        .timeout(const Duration(seconds: 15));
    verifyAccess();
    final row = rows.singleOrNull;
    final job = row?['id'];
    final sheets = row?['worksheet_ids'];
    if (row == null ||
        job is! String ||
        row['child_id'] != child ||
        sheets is! List ||
        !sheets.contains(id) ||
        (receipt != null && receipt != job)) {
      throw StateError('未找到这份练习卷的清理记录，请刷新生成历史');
    }
    if (row['status'] == 'completed') return WorksheetCleanupResult.completed;
    if (row['scope'] != 'worksheets' ||
        sheets.length != 1 ||
        row['status'] == 'superseded') {
      return WorksheetCleanupResult.relatedCleanup;
    }
    if (row['owner_id'] != owner) return WorksheetCleanupResult.otherParent;
    if (!const {'queued', 'running', 'failed'}.contains(row['status'])) {
      throw StateError('清理状态待确认，请刷新生成历史');
    }
    final response = await client.functions
        .invoke('permanent-cleanup', body: {'job_id': job})
        .timeout(const Duration(seconds: 20));
    verifyAccess();
    final data = response.data as Map?;
    if (!const {200, 202}.contains(response.status) || data?['job_id'] != job) {
      throw StateError('清理尚未确认，请重试同一记录');
    }
    return switch (data?['status']) {
      'queued' => WorksheetCleanupResult.queued,
      'running' => WorksheetCleanupResult.running,
      'completed' => WorksheetCleanupResult.completed,
      _ => throw StateError('清理尚未确认，请重试同一记录'),
    };
  }

  @override
  Future<void> create(
    String child,
    List<String> ids,
    Map<String, dynamic> config,
    String key,
  ) async {
    final owner = client.auth.currentUser?.id;
    if (owner == null) throw StateError('请先登录');
    final receipt = await client
        .rpc<String>(
          'request_worksheet',
          params: {
            'target_child_id': child,
            'question_ids': List<String>.of(ids),
            'config': jsonDecode(jsonEncode(config)),
            'request_id': key,
          },
        )
        .timeout(const Duration(seconds: 15));
    if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
    if (receipt != key) throw StateError('组卷回执不匹配，请查询原申请');
    await generate(key);
  }

  @override
  Future<void> generate(String id) async {
    final owner = client.auth.currentUser?.id;
    if (owner == null) throw StateError('请先登录');
    final result = await client.functions
        .invoke('worksheet-render', body: {'worksheet_id': id})
        .timeout(const Duration(seconds: 20));
    if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
    final data = result.data as Map?;
    if (!const {200, 202}.contains(result.status) ||
        data?['id'] != id ||
        !const {'running', 'ready'}.contains(data?['status'])) {
      throw StateError('生成尚未确认，请在历史记录重试同一份组卷');
    }
  }

  @override
  Future<List<Map<String, dynamic>>> history(String child) async {
    final owner = client.auth.currentUser?.id;
    if (owner == null) throw StateError('请先登录');
    final rows = <Map<String, dynamic>>[];
    for (var offset = 0; ; offset += 500) {
      final page = await client
          .from('worksheet_job_history')
          .select()
          .eq('child_id', child)
          .order('created_at', ascending: false)
          .order('id')
          .range(offset, offset + 499)
          .timeout(const Duration(seconds: 15));
      if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
      rows.addAll(page);
      if (page.length < 500) return rows;
    }
  }

  @override
  Future<Uint8List> download(String id, String child) async {
    final owner = client.auth.currentUser?.id;
    if (owner == null) throw StateError('请先登录');
    final row = await client
        .from('worksheet_job_history')
        .select('child_id,status,pdf_path,byte_size,sha256,is_expired')
        .eq('id', id)
        .eq('child_id', child)
        .single()
        .timeout(const Duration(seconds: 15));
    if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
    if (row['child_id'] != child) {
      throw WorksheetFileUnavailable('试卷不属于当前孩子');
    }
    if (row['is_expired'] == true) {
      throw WorksheetFileUnavailable('PDF 已超过30天保留期');
    }
    if (row['is_expired'] != false) throw StateError('无法确认 PDF 保留状态，请重试');
    if (row['status'] != 'ready') {
      throw WorksheetFileUnavailable('PDF 尚未完成或已删除');
    }
    final bytes = await client.storage
        .from('worksheets')
        .download(row['pdf_path'] as String)
        .timeout(const Duration(seconds: 30));
    if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
    verifyWorksheetBytes(
      bytes,
      row['byte_size'] as int,
      row['sha256'] as String,
    );
    return bytes;
  }
}
