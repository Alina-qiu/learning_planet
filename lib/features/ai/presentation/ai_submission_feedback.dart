import 'package:supabase_flutter/supabase_flutter.dart';

const _familyDisabled = '家庭 AI 已关闭。如需使用，请由家庭管理员在「AI 与隐私设置」开启。';
const _serviceUnavailable = '模型服务暂不可用。可稍后再试，或请运行服务的家长检查模型配置。';

String? aiAvailabilityMessage(Map<String, dynamic>? settings) {
  if (settings == null) return null;
  final reasons = [
    if (settings['enabled'] != true) _familyDisabled,
    if (settings['available'] != true) _serviceUnavailable,
  ];
  return reasons.isEmpty ? null : reasons.join();
}

/// Only these Edge responses confirm this attempt was rejected before dispatch.
String? aiSubmissionDenialMessage(Object error) {
  if (error is! FunctionException || error.details is! Map) {
    return null;
  }
  final reason = switch ((error.status, error.details['error'])) {
    (403, 'AI_LIMIT_REACHED') => '本月次数已用完，或剩余预算不足一次请求。请在「AI 与隐私设置」查看本月用量。',
    (403, 'AI_DISABLED') => _familyDisabled,
    (403 || 503, 'AI_UNAVAILABLE') => _serviceUnavailable,
    (403, 'AI_SOURCE_CHANGED') => '原题已更新或已移除。请点「结束或重新生成」，重新核对原题后再决定是否生成。',
    (403, 'AI_REPORT_CHANGED') => '本周统计已更新。请点「结束或重新生成」，核对最新汇总数据后再发送。',
    _ => null,
  };
  return reason == null ? null : '本次发送未调用模型。$reason';
}
