import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../application/auth_providers.dart';
import '../application/family_providers.dart';
import '../application/parent_child_access.dart';
import '../data/onboarding_repository.dart';
import '../domain/family.dart' show ParentPinVerification;
import '../../tasks/application/task_providers.dart';
import '../../tasks/data/schedule_repository.dart';
import '../../tasks/domain/schedule_config.dart';
import '../../tasks/domain/task_reward_presets.dart';
import '../../tasks/presentation/schedule_management_screen.dart';
import '../../growth/data/growth_repository.dart';
import '../../growth/presentation/growth_screen.dart';
import '../../economy/data/economy_repository.dart';
import '../../economy/presentation/economy_screen.dart';
import 'parent_mode_prompt.dart';
import 'app_sign_out.dart';
import '../../reports/presentation/configuration_time_scope.dart';

const starterRewards = {
  'cartoon': ('动画片30分钟', 120),
  'game': ('周末游戏30分钟', 220),
  'book': ('选择一本书', 500),
  'movie': ('家庭电影', 1200),
  'restaurant': ('喜欢的餐厅', 1800),
  'toy': ('普通玩具', 3000),
  'park': ('主题乐园或短途旅行', 8000),
};

class GettingStartedScreen extends ConsumerStatefulWidget {
  const GettingStartedScreen({
    required this.childId,
    required this.familyId,
    super.key,
  });
  final String childId, familyId;
  @override
  ConsumerState<GettingStartedScreen> createState() =>
      _GettingStartedScreenState();
}

class _GettingStartedScreenState extends ConsumerState<GettingStartedScreen> {
  Widget _timed(ConfigurationKind kind, Widget child) => ConfigurationTimeScope(
    childId: widget.childId,
    familyId: widget.familyId,
    kind: kind,
    child: child,
  );
  bool _busy = false, _understood = false;
  String? _error, _avatar, _pet;
  Future<void> _run(Future<void> Function(OnboardingRepository) action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action(ref.read(onboardingRepositoryProvider));
      if (!mounted) return;
      ref.invalidate(onboardingProvider(widget.childId));
      ref.invalidate(familiesProvider);
      ref.invalidate(growthProvider(widget.childId));
      ref.invalidate(tasksProvider(widget.childId));
      ref.invalidate(schedulesProvider(widget.childId));
      ref.invalidate(
        economyDataProvider((
          childId: widget.childId,
          familyId: widget.familyId,
        )),
      );
    } catch (error) {
      if (mounted) setState(() => _error = '操作尚未确认：$error。可刷新查看进度或重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _parentEdit<T>(
    Widget editor,
    Future<void> Function(OnboardingRepository, T) save,
  ) => _run((repository) async {
    final navigator = Navigator.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    final route = ModalRoute.of(context);
    final target = (family: widget.familyId, child: widget.childId);
    final owner = ref.read(authAccountIdProvider);
    final revision = ref.read(parentAuthorizationRevisionProvider);
    final selected = ref.read(selectedChildIdProvider);
    if (owner == null || ref.read(signingOutProvider)) return;
    bool sameGuide() =>
        mounted &&
        route?.isActive == true &&
        !ref.read(signingOutProvider) &&
        ref.read(authAccountIdProvider) == owner &&
        ref.read(parentAuthorizationRevisionProvider) == revision &&
        ref.read(selectedChildIdProvider) == selected;
    ParentPinVerification? granted;
    try {
      if (ref.read(activeParentFamilyProvider) != target.family) {
        await enterParentMode(
          context,
          ref,
          target.family,
          isCurrent: sameGuide,
          onAuthorized: (result) => granted = result,
        );
        if (granted == null) return;
      }
      if (!sameGuide() || route?.isCurrent != true) return;
      final access = ref.read(parentChildAccessProvider(target));
      if (access?.homeChild != target.child ||
          !hasParentChildAccess(ref, target, access)) {
        return;
      }
      final config = await navigator.push<T>(
        MaterialPageRoute(
          builder: (_) => Consumer(
            builder: (_, editorRef, _) =>
                editorRef.watch(parentChildAccessProvider(target)) == access
                ? editor
                : Scaffold(
                    appBar: AppBar(),
                    body: const Center(child: Text('家长授权或当前孩子已变化，请返回指引。')),
                  ),
          ),
        ),
      );
      if (config == null || !sameGuide() || route?.isCurrent != true) return;
      if (!hasParentChildAccess(ref, target, access)) {
        throw StateError('家长授权已变化，请重新验证');
      }
      await save(repository, config);
    } finally {
      // The guide itself may have been removed while its editor was open.
      final grant = granted;
      if (grant != null &&
          navigator.mounted &&
          !container.read(signingOutProvider) &&
          container.read(authAccountIdProvider) == owner &&
          container.read(parentAuthorizationRevisionProvider) == revision &&
          container.read(parentFamilyIdProvider) == target.family &&
          container.read(parentAuthorizedUntilProvider) ==
              grant.authorizedUntil) {
        await exitParentMode(
          navigator.context,
          revoke: (family) async {
            final until = grant.serverAuthorizedUntil;
            if (until != null) {
              await family.releaseParentAuthorization(
                familyId: target.family,
                serverAuthorizedUntil: until,
              );
            }
          },
        );
      }
    }
  });

  Future<void> _rules(Map<String, dynamic> data) =>
      _parentEdit<StarterRulesConfig>(
        _timed(
          ConfigurationKind.rules,
          StarterRulesEditor(
            data: data,
            familyId: widget.familyId,
            childId: widget.childId,
          ),
        ),
        (repository, config) => repository.configure(
          widget.childId,
          config.preset,
          config.limit,
          config.rewards,
        ),
      );

  Future<void> _firstTask(Map<String, dynamic> data) {
    final child = data['child'] as Map;
    final preset =
        taskRewardPresets[child['starter_task_preset']] ??
        taskRewardPresets['study20']!;
    return _parentEdit<ScheduleConfig>(
      _timed(
        ConfigurationKind.task,
        ScheduleEditor(
          today: DateTime.parse(data['today'] as String),
          defaults: preset.defaults,
        ),
      ),
      (repository, config) => repository.firstTask(widget.childId, config),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('首次使用指引'),
      actions: [
        IconButton(
          tooltip: '刷新引导进度',
          onPressed: _busy
              ? null
              : () => ref.invalidate(onboardingProvider(widget.childId)),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: ref
        .watch(onboardingProvider(widget.childId))
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('引导进度暂时无法读取：$error'),
                FilledButton(
                  onPressed: () =>
                      ref.invalidate(onboardingProvider(widget.childId)),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
          data: (data) {
            final child = data['child'] as Map<String, dynamic>;
            final appearance = data['appearance'] as Map<String, dynamic>;
            final pets = (data['pets'] as List).cast<Map<String, dynamic>>();
            final step = child['guide_step'] as int;
            final rules = child['starter_rules_at'] != null;
            final task = data['has_task'] == true;
            final needsTaskToday = !task && data['has_template'] == true;
            final complete = child['onboarding_completed_at'] != null;
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  '${child['nickname']}，欢迎来到学习星球',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const Text('设置会保存，可以先返回大厅，下次从这里继续。引导不会增加或消耗金币、XP。'),
                if (_busy) const Text('正在处理…'),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(rules ? '家长规则已确认' : '家长准备：积分与奖励'),
                        Text(
                          '每日金币软上限 ${data['daily_limit']} · 已上架 ${data['active_rewards']} 项奖励',
                        ),
                        const Text(
                          '默认积分模板会填入新任务，创建时仍可调整。超出软上限的金币待家长确认，XP照常获得。',
                        ),
                        OutlinedButton(
                          onPressed: _busy ? null : () => _rules(data),
                          child: Text(rules ? '查看或调整初始规则' : '家长设置积分与奖励'),
                        ),
                      ],
                    ),
                  ),
                ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          step == 3 ? '三步引导已完成' : '孩子引导 · 第 ${step + 1} / 3 步',
                        ),
                        if (step == 0) ...[
                          const Text('选择你的角色。以后可以在“我的角色”里更换。'),
                          Wrap(
                            spacing: 8,
                            children: [
                              for (final entry in avatarLabels.entries)
                                ChoiceChip(
                                  label: Text(entry.value),
                                  selected:
                                      (_avatar ?? appearance['avatar']) ==
                                      entry.key,
                                  onSelected: _busy
                                      ? null
                                      : (_) =>
                                            setState(() => _avatar = entry.key),
                                ),
                            ],
                          ),
                        ],
                        if (step == 1) ...[
                          const Text('选择一位学习伙伴，一起开始。伙伴只是成长装扮，不影响学习奖励。'),
                          Wrap(
                            spacing: 8,
                            children: [
                              for (final pet in pets)
                                ChoiceChip(
                                  label: Text(pet['title'] as String),
                                  selected:
                                      (_pet ?? appearance['pet']) == pet['key'],
                                  onSelected: _busy
                                      ? null
                                      : (_) => setState(
                                          () => _pet = pet['key'] as String,
                                        ),
                                ),
                            ],
                          ),
                        ],
                        if (step == 2) ...[
                          const Text(
                            '1. 先开始任务，休息时可以暂停。错题复习要逐题作答。\n2. 完成后由服务器确认金币和XP；断网时先保存在本机。\n3. 金币可以申请家庭奖励，需要家长批准和兑现。XP用于成长，晚开始或放弃不会扣已有奖励。',
                          ),
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            value: _understood,
                            onChanged: _busy
                                ? null
                                : (value) =>
                                      setState(() => _understood = value!),
                            title: const Text('我知道怎样开始和兑换奖励了'),
                          ),
                        ],
                        if (step < 3)
                          FilledButton(
                            onPressed:
                                _busy ||
                                    (step == 2 && !_understood) ||
                                    (step == 1 &&
                                        (_pet ?? appearance['pet']) == null)
                                ? null
                                : () => _run((repository) async {
                                    await repository.advance(
                                      widget.childId,
                                      step,
                                      step == 0
                                          ? (_avatar ??
                                                appearance['avatar'] as String)
                                          : step == 1
                                          ? (_pet ??
                                                appearance['pet'] as String)
                                          : null,
                                    );
                                    _avatar = null;
                                    _pet = null;
                                  }),
                            child: Text(
                              step == 0
                                  ? '确认角色，下一步'
                                  : step == 1
                                  ? '确认伙伴，下一步'
                                  : '完成三步引导',
                            ),
                          ),
                        if (step == 3)
                          TextButton(
                            onPressed: () => Navigator.of(context).push<void>(
                              MaterialPageRoute(
                                builder: (_) => GrowthScreen(
                                  childId: widget.childId,
                                  familyId: widget.familyId,
                                  nickname: child['nickname'] as String,
                                ),
                              ),
                            ),
                            child: const Text('查看我的角色与伙伴'),
                          ),
                      ],
                    ),
                  ),
                ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(task ? '首个任务已创建' : '家长准备：创建第一个任务'),
                        if (!task)
                          Text(
                            needsTaskToday
                                ? '已有任务安排。请再创建一项今天可以开始的任务。'
                                : '从家庭今天开始，保存后即可在大厅开始任务。',
                          ),
                        OutlinedButton(
                          onPressed: _busy
                              ? null
                              : task
                              ? () => Navigator.of(context).push<void>(
                                  MaterialPageRoute(
                                    builder: (_) => ScheduleManagementScreen(
                                      childId: widget.childId,
                                      familyId: widget.familyId,
                                    ),
                                  ),
                                )
                              : () => _firstTask(data),
                          child: Text(
                            task
                                ? '查看任务配置'
                                : needsTaskToday
                                ? '创建今天的任务'
                                : '创建第一个任务',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                FilledButton(
                  onPressed: _busy || !rules || step != 3 || !task
                      ? null
                      : () => _run((repository) async {
                          await repository.finish(widget.childId);
                          if (!mounted || !context.mounted) return;
                          ref.invalidate(familiesProvider);
                          Navigator.pop(context);
                        }),
                  child: Text(complete ? '返回冒险大厅' : '设置完成，开始冒险'),
                ),
              ],
            );
          },
        ),
  );
}

class StarterRulesConfig {
  const StarterRulesConfig(this.preset, this.limit, this.rewards);
  final String preset;
  final int limit;
  final List<String> rewards;
}

class StarterRulesEditor extends ConsumerStatefulWidget {
  const StarterRulesEditor({
    required this.data,
    required this.familyId,
    required this.childId,
    super.key,
  });
  final Map<String, dynamic> data;
  final String familyId, childId;
  @override
  ConsumerState<StarterRulesEditor> createState() => _StarterRulesEditorState();
}

class _StarterRulesEditorState extends ConsumerState<StarterRulesEditor> {
  final _form = GlobalKey<FormState>();
  late String _preset =
      (widget.data['child'] as Map)['starter_task_preset'] as String;
  late final _limit = TextEditingController(
    text: '${widget.data['daily_limit']}',
  );
  Set<String>? _rewards;

  Future<void> _manageShop() async {
    final target = (family: widget.familyId, child: widget.childId);
    final access = ref.read(parentChildAccessProvider(target));
    if (!hasParentChildAccess(ref, target, access)) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => Consumer(
          builder: (_, shopRef, _) =>
              shopRef.watch(parentChildAccessProvider(target)) == access
              ? EconomyScreen(childId: target.child, familyId: target.family)
              : Scaffold(
                  appBar: AppBar(),
                  body: const Center(child: Text('家长授权或当前孩子已变化，请返回指引。')),
                ),
        ),
      ),
    );
    if (!mounted || !hasParentChildAccess(ref, target, access)) return;
    ref.invalidate(starterRewardShopProvider(target.family));
    ref.invalidate(onboardingProvider(target.child));
  }

  Widget _shopFields(StarterRewardShop shop) {
    final selected =
        (_rewards ?? (shop.total == 0 ? {'cartoon', 'book'} : <String>{}))
            .difference(shop.existing.keys.toSet());
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (shop.total > 0) ...[
          Text('家庭商城已有 ${shop.total} 项奖励，${shop.active} 项已上架'),
          for (final key in starterRewards.keys)
            if (shop.existing[key] case final reward?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('${reward.title} · ${reward.cost}金币'),
                subtitle: Text(reward.active ? '已有 · 已上架' : '已有 · 已下架'),
              ),
          if (shop.total > shop.existing.length)
            Text('另有 ${shop.total - shop.existing.length} 项自定义奖励，可在商城中查看。'),
          OutlinedButton(onPressed: _manageShop, child: const Text('管理家庭商城奖励')),
          const Text('在商城中编辑奖励可以调整价格或重新上架。'),
        ],
        if (starterRewards.keys.any((key) => !shop.existing.containsKey(key)))
          const Text('选择要加入商城的家庭奖励'),
        for (final entry in starterRewards.entries)
          if (!shop.existing.containsKey(entry.key))
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: selected.contains(entry.key),
              onChanged: (value) => setState(() {
                _rewards = {...selected};
                if (value == true) {
                  _rewards!.add(entry.key);
                } else {
                  _rewards!.remove(entry.key);
                }
              }),
              title: Text('${entry.value.$1} · ${entry.value.$2}金币'),
            ),
        FilledButton(
          onPressed: () {
            if (!_form.currentState!.validate()) return;
            if (selected.isEmpty && shop.active == 0) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('请选择一项新奖励或在商城中上架已有奖励')),
              );
              return;
            }
            Navigator.pop(
              context,
              StarterRulesConfig(
                _preset,
                int.parse(_limit.text),
                selected.toList(),
              ),
            );
          },
          child: const Text('确认保存初始规则'),
        ),
      ],
    );
  }

  @override
  void dispose() {
    _limit.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('初始积分与家庭奖励')),
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Form(
        onChanged: () => ConfigurationTimeScope.activity(context),
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: _preset,
              decoration: const InputDecoration(labelText: '默认任务积分模板'),
              items: [
                for (final entry in taskRewardPresets.entries)
                  DropdownMenuItem(
                    value: entry.key,
                    child: Text(entry.value.label),
                  ),
              ],
              onChanged: (value) => setState(() => _preset = value!),
            ),
            TextFormField(
              controller: _limit,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '每日金币软上限（0–10000）',
                helperText: '默认150；超过部分需家长确认，XP不受影响。',
                helperMaxLines: 2,
              ),
              validator: (raw) {
                final value = int.tryParse(raw ?? '');
                return value == null || value < 0 || value > 10000
                    ? '请输入0至10000的整数'
                    : null;
              },
            ),
            const SizedBox(height: 20),
            ref
                .watch(starterRewardShopProvider(widget.familyId))
                .when(
                  skipLoadingOnRefresh: false,
                  data: _shopFields,
                  loading: () => const LinearProgressIndicator(),
                  error: (_, _) => Column(
                    children: [
                      const Text('暂时无法读取家庭商城奖励'),
                      TextButton(
                        onPressed: () => ref.invalidate(
                          starterRewardShopProvider(widget.familyId),
                        ),
                        child: const Text('重新读取商城'),
                      ),
                    ],
                  ),
                ),
          ],
        ),
      ),
    ),
  );
}
