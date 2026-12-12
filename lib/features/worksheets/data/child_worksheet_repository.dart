import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../tasks/application/task_providers.dart';
import '../../tasks/data/offline_task_repository.dart';
import 'worksheet_repository.dart';

abstract interface class ChildWorksheetRepository {
  Future<String> create(String child, List<String> ids, String key);
  Future<void> generate(String child, String id);
  Future<Map<String, dynamic>> status(String child, String id);
  Future<Uint8List> download(String child, String id);
}

bool isChildWorksheetRequestUnavailable(Object error) =>
    error is WorksheetFileUnavailable ||
    error is PostgrestException &&
        (const {'42501', 'PT410'}.contains(error.code) ||
            error.code == 'P0001' &&
                const {
                  '题目不属于当前孩子或已经移除',
                  // Cleanup scrubs the stored question list even if create's
                  // original acknowledgement never reached the device.
                  '组卷标识已用于其他内容',
                }.contains(error.message));

final childWorksheetRepositoryProvider = Provider<ChildWorksheetRepository>((
  ref,
) {
  final client = taskSupabaseClient(ref.watch(taskRepositoryProvider));
  if (client == null) throw StateError('请配置 Supabase');
  return SupabaseChildWorksheetRepository(client);
});

class SupabaseChildWorksheetRepository implements ChildWorksheetRepository {
  SupabaseChildWorksheetRepository(this._client);
  final SupabaseClient _client;

  String get _owner =>
      _client.auth.currentUser?.id ?? (throw StateError('请先登录'));

  void _checkOwner(String owner) {
    if (_client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
  }

  @override
  Future<String> create(String child, List<String> ids, String key) async {
    final owner = _owner;
    final receipt = await _client
        .rpc<String>(
          'request_child_worksheet',
          params: {
            'target_child_id': child,
            'question_ids': List<String>.of(ids),
            'request_id': key,
          },
        )
        .timeout(const Duration(seconds: 15));
    _checkOwner(owner);
    if (receipt != key) throw StateError('练习卷回执不匹配，请核对原申请');
    return receipt;
  }

  @override
  Future<void> generate(String child, String id) async {
    final owner = _owner;
    final result = await _client.functions
        .invoke(
          'worksheet-render',
          body: {'mode': 'child', 'child_id': child, 'worksheet_id': id},
        )
        .timeout(const Duration(seconds: 20));
    _checkOwner(owner);
    final data = result.data;
    if (data is! Map ||
        data['id'] != id ||
        !const {'running', 'ready'}.contains(data['status'])) {
      throw StateError('尚未确认生成，请重试这份练习卷');
    }
  }

  @override
  Future<Map<String, dynamic>> status(String child, String id) async {
    final owner = _owner;
    final row = await _client
        .rpc<Map<String, dynamic>>(
          'read_child_worksheet',
          params: {'target_child_id': child, 'target_worksheet_id': id},
        )
        .timeout(const Duration(seconds: 15));
    _checkOwner(owner);
    if (row['id'] != id || row['child_id'] != child) {
      throw WorksheetFileUnavailable('找不到当前孩子的这份练习卷');
    }
    return row;
  }

  @override
  Future<Uint8List> download(String child, String id) async {
    final owner = _owner;
    final row = await status(child, id);
    _checkOwner(owner);
    if (row['status'] != 'ready') throw WorksheetFileUnavailable('文件未生成或已过期');
    final size = row['byte_size'], hash = row['sha256'];
    if (size is! int ||
        size < 5 ||
        size > 20971520 ||
        hash is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) {
      throw StateError('无法核对 PDF 文件大小或校验值');
    }
    try {
      final response = await _client.functions
          .invoke(
            'worksheet-render',
            headers: {'Accept': 'application/octet-stream'},
            body: {
              'mode': 'child_download',
              'child_id': child,
              'worksheet_id': id,
            },
          )
          .timeout(const Duration(seconds: 30));
      _checkOwner(owner);
      final bytes = response.data;
      if (bytes is! Uint8List) throw StateError('未收到 PDF 文件');
      verifyWorksheetBytes(bytes, size, hash);
      return bytes;
    } on FunctionException catch (error) {
      if (const {401, 403, 404, 410}.contains(error.status)) {
        throw WorksheetFileUnavailable('文件已失效，请返回重新组卷');
      }
      rethrow;
    }
  }
}
