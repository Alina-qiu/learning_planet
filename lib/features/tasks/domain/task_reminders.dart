import 'task_item.dart';
import 'schedule_config.dart';

/// Keep merged reminders for the remaining tasks, including future templates.
List<Map<String, dynamic>> filterTaskReminders(
  List<Map<String, dynamic>> reminders,
  List<TaskItem> tasks,
) {
  final terminal = tasks.where((task) => task.isTerminal).toList();
  return filterReminderTasks(
    reminders,
    (entry) => !terminal.any(
      (task) =>
          entry['task_id'] == task.id ||
          task.templateId != null &&
              entry['template_id'] == task.templateId &&
              entry['due_date'] == scheduleDate(task.dueDate),
    ),
    preserveLegacy: true,
  );
}

typedef ReminderTaskFilter = bool Function(Map<String, dynamic> task);

List<Map<String, dynamic>> filterReminderTasks(
  List<Map<String, dynamic>> reminders,
  ReminderTaskFilter keep, {
  bool preserveLegacy = false,
}) {
  final result = <Map<String, dynamic>>[];
  for (final row in reminders) {
    final entries = row['tasks'];
    if (entries is! List) {
      if (preserveLegacy) result.add(row);
      continue;
    }
    final kept = entries.cast<Map<String, dynamic>>().where(keep).toList();
    if (kept.isEmpty) continue;
    final titles =
        kept.map((entry) => entry['title'] as String).toSet().toList()..sort();
    result.add({...row, 'tasks': kept, 'titles': titles.join('、')});
  }
  return result;
}
