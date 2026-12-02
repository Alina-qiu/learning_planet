import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/app/theme.dart';
import 'package:learning_planet/features/tasks/presentation/task_management_screen.dart';
import 'package:learning_planet/features/tasks/presentation/schedule_management_screen.dart';
import 'package:learning_planet/features/tasks/domain/schedule_config.dart';
import 'package:learning_planet/features/tasks/domain/schedule_snapshot.dart';
import 'package:learning_planet/features/tasks/domain/task_priority.dart';
import 'package:learning_planet/features/tasks/domain/task_reward_presets.dart';
import 'package:learning_planet/features/tasks/domain/task_growth_category.dart';
import 'package:learning_planet/features/tasks/data/schedule_repository.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'widget_test.dart' show FakeTaskRepository;

void main() {
  testWidgets('编辑未来模板可选择完整周期，也可将开始日改回', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ScheduleEditor(
          today: DateTime(2026, 1, 1),
          initial: const {
            'title': '阅读',
            'starts_on': '2026-12-15',
            'ends_on': '2027-12-16',
          },
        ),
      ),
    );
    await tester.tap(find.text('结束：2027-12-16'));
    await tester.pumpAndSettle();
    final endPicker = tester.widget<DatePickerDialog>(
      find.byType(DatePickerDialog),
    );
    expect(endPicker.firstDate, DateTime(2026, 12, 15));
    expect(endPicker.lastDate, DateTime(2027, 12, 16));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    Future<DatePickerDialog> openStart() async {
      await tester.tap(find.textContaining('开始：'));
      await tester.pumpAndSettle();
      return tester.widget<DatePickerDialog>(find.byType(DatePickerDialog));
    }

    await openStart();
    await tester.tap(find.text('18'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('开始：2026-12-18'), findsOneWidget);
    await openStart();
    await tester.tap(find.text('14'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('开始：2026-12-14'), findsOneWidget);
    expect(find.text('结束：2027-12-15'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('计划范围与自定义日期使用日历日，与输入时刻无关', () {
    ScheduleConfig config(DateTime end) => ScheduleConfig(
      title: '自选阅读',
      startsOn: DateTime.utc(2026, 1, 1, 23),
      endsOn: end,
      recurrence: ScheduleRecurrence.custom,
      startTime: '16:00',
      dueTime: '17:00',
      customDates: [DateTime.utc(2026, 1, 1)],
    );
    expect(config(DateTime.utc(2026, 1, 1)).toJson()['ends_on'], '2026-01-01');
    expect(config(DateTime.utc(2027, 1, 2)).toJson()['ends_on'], '2027-01-02');
    expect(
      () => config(DateTime.utc(2027, 1, 3)).toJson(),
      throwsFormatException,
    );
  });

  testWidgets('伪造客户端模式开关不能显示创建或补签入口', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          taskRepositoryProvider.overrideWithValue(FakeTaskRepository()),
        ],
        child: MaterialApp(
          theme: buildAppTheme(),
          home: const TaskManagementScreen(
            childId: 'child-1',
            childNickname: '星宝',
            familyId: 'family-1',
            isParentMode: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byTooltip('家长补签'), findsNothing);
  });
  test('学习及阅读预设在成长月报中归类为学习，生活习惯由家长选择', () {
    expect(
      taskRewardPresets.map(
        (key, preset) => MapEntry(key, preset.defaults['growth_category']),
      ),
      {
        'study10': 'learning',
        'study20': 'learning',
        'reading20': 'learning',
        'habit': 'general',
      },
    );
  });
  testWidgets('周期编辑器可调整预设的分类、优先级和目标时长', (tester) async {
    ScheduleConfig? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                saved = await Navigator.of(context).push<ScheduleConfig>(
                  MaterialPageRoute(
                    builder: (_) => ScheduleEditor(
                      today: DateTime(2026, 9, 16),
                      defaults: taskRewardPresets['reading20']!.defaults,
                    ),
                  ),
                );
              },
              child: const Text('打开配置'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开配置'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextFormField, '任务名称'), '每日阅读');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<TaskPriority>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('挑战').last);
    await tester.pumpAndSettle();
    final category = find.byType(DropdownButtonFormField<TaskGrowthCategory>);
    await tester.ensureVisible(category);
    await tester.tap(category);
    await tester.pumpAndSettle();
    await tester.tap(find.text('探索').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.widgetWithText(TextFormField, '目标时长（分钟）'),
      200,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '目标时长（分钟）'),
      '30',
    );
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('保存配置'),
      250,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存配置'));
    await tester.pumpAndSettle();
    expect(saved?.title, '每日阅读');
    expect(saved?.recurrence, ScheduleRecurrence.daily);
    expect(saved?.priority, TaskPriority.challenge);
    expect(saved?.toJson()['growth_category'], 'exploration');
    expect(saved?.expectedMinutes, 30);
    expect(tester.takeException(), isNull);
  });
  testWidgets('孩子可核对每周、指定与一次性执行日，查看批准请假并展开完整日期', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          schedulesProvider.overrideWith(
            (ref, id) async => ScheduleSnapshot(
              childId: id,
              familyId: 'family-1',
              fetchedAt: DateTime.utc(2026, 9, 16),
              familyToday: '2026-09-16',
              items: [
                {
                  'id': 'template-1',
                  'title': '阅读计划',
                  'recurrence': 'weekly',
                  'recurrence_rule': {
                    'weekdays': [4, 1, 4],
                  },
                  'starts_on': '2026-09-16',
                  'ends_on': '2026-09-30',
                  'start_time': '16:00',
                  'due_time': '20:00',
                  'coin_reward': 20,
                  'xp_reward': 30,
                  'long_plans': {
                    'id': 'plan-1',
                    'minimum_rate': .8,
                    'bonus_coins': 100,
                    'bonus_xp': 100,
                    'settled_at': null,
                    'plan_leaves': [
                      {'leave_date': '2026-09-18'},
                    ],
                    'progress': {'expected': 14, 'completed': 7, 'rate': .5},
                    'plan_stage_rewards': [],
                    'plan_bonus_tiers': [],
                  },
                },
                {
                  'id': 'custom-template',
                  'title': '拼音练习',
                  'recurrence': 'custom',
                  'recurrence_rule': {
                    'dates': [
                      '2026-09-29',
                      '2026-09-17',
                      '2026-09-25',
                      '2026-09-23',
                      '2026-09-17',
                    ],
                  },
                  'starts_on': '2026-09-16',
                  'ends_on': '2026-09-30',
                  'start_time': '15:00',
                  'due_time': '16:00',
                  'coin_reward': 5,
                  'xp_reward': 5,
                },
                {
                  'id': 'one-time-template',
                  'title': '博物馆参观',
                  'recurrence': 'once',
                  'recurrence_rule': {'date': '2026-09-19'},
                  'starts_on': '2026-09-16',
                  'ends_on': '2026-09-30',
                  'start_time': '08:00',
                  'due_time': '12:00',
                  'coin_reward': 5,
                  'xp_reward': 5,
                },
              ],
            ),
          ),
          remindersProvider.overrideWith((ref, id) async => []),
        ],
        child: MaterialApp(
          theme: buildAppTheme(),
          home: const ScheduleManagementScreen(
            childId: 'child-1',
            familyId: 'family-1',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('完成率 50.0%'), findsOneWidget);
    expect(find.text('每周 · 周一、周四 · 2026-09-16 至 2026-09-30'), findsOneWidget);
    expect(find.text('一次性 · 2026-09-19'), findsOneWidget);
    expect(find.text('已批准请假：2026-09-18'), findsOneWidget);
    expect(find.text('2026-09-17、2026-09-23、2026-09-25'), findsOneWidget);
    expect(find.text('2026-09-29'), findsNothing);
    await tester.tap(find.text('执行日（共 4 天）'));
    await tester.pumpAndSettle();
    expect(find.text('2026-09-29'), findsOneWidget);
    expect(find.text('批准请假'), findsNothing);
    expect(find.text('到期结算'), findsNothing);
    expect(find.byType(FloatingActionButton), findsNothing);
  });
}
