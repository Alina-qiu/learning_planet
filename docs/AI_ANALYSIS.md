# AI 分类建议与隐私控制

对应 PRD 7.1 的 V1.1 题目结构化、7.2 输出约束及隐私要求。迁移032、客户端和 Edge 代码已有本地验证；默认关闭，尚未部署、配置真实供应商或完成真实教材及家庭试用。没有实际发送儿童数据。

## 本次范围

- 家庭管理 → AI 与隐私：启用开关、每月请求上限、预估预算和分析正文保留期。管理员可启用及调整参数，所有已通过 PIN 的家长均可关闭。
- 手工录题或 OCR 校对 → AI 分类建议：仅发送当前校对文字、学科和服务端孩子年级。请求不含图片、身份资料、答案、历史记录或内部 UUID。
- 分类接口根据题干建议语文、数学或英语，同时返回知识点、参考难度和候选错因。任一学科都缺少依据时可返回空建议。家长可单独勾选学科，也可采纳知识点和错因。学科有独立置信度，低于 80% 时界面提示对照题目核对。回到草稿后仍可手动修改，点击保存才会改变错题本的学科筛选结果。参考难度供审核。
- 新分类请求使用 `question-structure-v2`。以前的 v1 回执仍可打开，草稿保留家长原选学科。候选错因写入可编辑备注。ERR-04 的六类人工错误原因由家长根据孩子的实际作答单独标记。[分类回归](../scripts/test_ai_analysis.mjs) · [本机两户验证](../build/family-report-mastery-20261201/model/verification.json)
- 迁移034及同一网关另增[相似题生成与规则复算](SIMILAR_QUESTIONS.md)：来源版本绑定、答案显隐、编辑审核、反馈及持久采纳。迁移036增加[AI学习周报与逐条依据/反馈](AI_WEEKLY_REPORTS.md)；三种用途共用额度、保留和清理。AI不直接发奖或修改掌握状态，拼音继续使用本地读音候选。

## 请求与额度

客户端在现有加密数据库中按账号、孩子保存请求 UUID、冻结输入和清理版本。每个孩子同时保留一个待核对请求。恢复页面只查询原请求，不会自动发送；输入变更后不能采纳旧题结果。

Edge 使用 Auth 验证传入 bearer，再读取该已验证 JWT 的登录会话编号。服务端检查账号、家庭、会话 PIN、孩子清理版本、家庭开关及网关配置。客户端无法调用 claim/finish，也无法直接读取私有表或 claim token。

家庭设置锁与请求锁保证同一请求只领取一次；摘要绑定原输入，重放只返回状态。领取同时占用月次数和预估预算，额度按 UTC 自然月计算。失败、超时、进程终止或保存结果失败均不自动退款或再调用模型。长时间无结果时，家长可明确结束本次请求，再决定是否新建请求。

每次请求会按服务器的 `reserve_cents` 占用一部分家庭月预算。到达次数上限或剩余额度不足时，网关会在调用模型之前拒绝请求。供应商按实际 token 用量结算，家长可以用供应商账单核对开销。

家庭试用可在「家庭管理 → AI 与隐私」分别选择每月 1、5 或 10 次，以及每月 1、5 或 10 元的预估预算。原有较高选项继续可用。保存额度时可以保持 AI 关闭。家长授权到期后，需要重新打开设置才能查看该家庭的用量。

以 2026-12-02 核对的 `deepseek-flash` 人民币价格估算，假设一次请求含 1,000 个未命中缓存的输入 token 和 500 个输出 token，每次约 0.003 元（空闲）或 0.006 元（高峰）。两户家庭合计 100 次同样用量约 0.30–0.60 元，仅含模型费用。试用初期可以先关闭 AI，等各家愿意尝试时，再分别设月次数和正文保留期。[DeepSeek 官方价格](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)

自己和同学家庭试用时，可以先在这台电脑上建立两个虚构家庭，保持 AI 关闭，试录题、复习和组卷。两家需要各自在家登录时，再准备双方都能访问的后端，各用自己的家长账号、家庭和 PIN。本机服务默认只监听本机。若以后启用模型，由服务端持有一个 DeepSeek API 密钥，各家长在自己的家庭内决定是否开放。手机直接使用 App，这条调用路径无需安装 DeepSeek Harness。[本机试用步骤](LOCAL_DEBUG.md) · [两个家庭、三种 AI 功能的零费用验收](../build/classroom-worksheet-20261202/model-final.log)

想在这台 Windows 电脑复验时，在项目目录运行 `./scripts/local_backend.ps1 -Command test-ai`。该检查会启动临时数据库、身份服务和应用的 AI 函数，仅允许该函数连接本机。测试用虚构数据模拟分类、相似题和周报的成功回答，以及输入审核拒绝的回执。真实教材上的答案质量及供应商账单需在另行启用真实服务后确认。

取消在服务端建立屏障，阻止未开始的同编号请求；已发往供应商的请求无法撤回。已领取请求在关闭设置、永久清理、取消或账号注销后，迟到输出会被丢弃。新设置采用版本比较，避免两台设备静默覆盖。

两户虚构家庭共提交了三次成功请求和一次模拟的输入审核拒绝。拒绝回执不会保存供应商返回的原文。重复提交复用同一回执，超出家庭额度的请求在调用模型之前被拦下。[本机验收日志](../build/review-income-20261202/model-local.log) · [DeepSeek 内容审核](https://api-docs.deepseek.com/zh-cn/guides/safety/)

## 模型边界

业务界面与 RPC 依赖统一结果，包括 `model_version`、`prompt_version`、`confidence`、`raw_output`、`structured_output` 和 `safety_flags`。服务端可选择 DeepSeek 或 OpenAI Responses API。错题分类、相似题和学习周报共用家庭月额度。领取请求时绑定模型。

适配器向固定地址发送 `store:false` 和 JSON Schema。错题分类最多输出 1,500 token，相似题和周报各为 2,500 token，请求限时 20 秒。服务端校验完成状态、字段、长度、枚举、置信度及输出大小。拒答或安全过滤按受限结果处理。低于 80% 的置信度会标注，家长仍需核对建议。[DeepSeek Responses API](https://api-docs.deepseek.com/api/create-response/)

结构化输出协议依据 [OpenAI Structured Outputs](https://developers.openai.com/api/docs/guides/structured-outputs)。`store:false` 用于关闭响应应用状态存储，并不等于零数据保留；供应商仍可能保留安全审查日志，见 [OpenAI 数据控制](https://developers.openai.com/api/docs/guides/your-data)。应用内保留期限只约束本服务，不冒充供应商删除能力。

## 保留、导出与删除

| 数据 | 位置与期限 |
|---|---|
| 待核对输入 | 本机加密数据库；明确结束、采纳、相关永久清理、孩子删除或账号数据清理时移除；不缓存模型响应 |
| 输入摘要、UUID、状态、模型/提示版本及预算占用 | 私有 PostgreSQL 回执；不保存原题输入；孩子删除或请求者注销时删除，家庭汇总额度独立保留到家庭删除 |
| 原始模型文本和结构化建议 | 可选1/7/30天；读取时强制过期，Cron每分钟物理清除；关闭、结束或采纳时提前清除 |
| 导出临时副本 | 新增 `ai_analysis` 类别，排除输入摘要与 claim token；正文清除、缩短期限或请求删除时撤销相关服务端导出快照 |
| 用户已保存的 ZIP / 已采纳的题目字段 | ZIP归用户管理；已采纳字段成为普通题目内容，按题目清理流程处理 |

题目分析只关联孩子，不能可靠判断它源自哪一道已保存错题。因此任何该孩子的永久清理入队时，保守清除该孩子的所有分析正文并递增清理版本；尚未发送的旧草稿也无法再领取模型调用。客户端相应清除该孩子的 AI 输入草稿，其他孩子不受影响。账号注销同时删除该家长在他人家庭中的 AI 请求，并保留共享孩子档案。

## 部署条件

1. 按序应用项目迁移并核对 RLS/RPC 权限。080 启用供应商选择，090 让新版网关领取包含学科建议的分类请求。先升级数据库，再部署新版网关，正在处理和已完成的旧请求保留原协议。若在迁移后启用 pg_cron，用同一运维数据库角色执行维护作业注册脚本，在 `cron.job_run_details` 中核对每分钟清理过期正文的 `learning-planet-ai-retention` 作业。[分类协议迁移](../supabase/migrations/202612010090_ai_classification_subject.sql) · [维护作业注册](../supabase/operations/enable_task_maintenance.sql)
2. 在服务端 Edge secrets 中配置所选供应商的密钥，DeepSeek 对应 `DEEPSEEK_API_KEY`，OpenAI 对应 `OPENAI_API_KEY`。部署 `ai-analysis`，该入口会验证 Auth 和当前家长会话。
3. 在受控运维 SQL 中配置 `ai_gateway_config` 的供应商、经过实际教材评测的固定模型版本和校准后的 `reserve_cents`。模型默认空值、网关默认关闭，不推荐或写死未验证型号。
4. 验证模型严格结构化输出支持、访问地区和账户条件、供应商数据保留、超时、成本及错误日志脱敏，再由部署人员启用网关。家庭设置仍默认关闭，需要管理员另行启用。
5. 按项目原计划完成两周核心闭环家庭试用，再开放 AI 增强。验证 Android/iOS 的退出、杀进程、PIN 到期、两端关闭、弱网重复点击、正文过期及后台清理。

操作 SQL 示例仅供审核，不能直接复制占位值上线：

```sql
-- 通过部署人员的可信数据库连接执行；此表不向应用角色授权。
update public.ai_gateway_config
set enabled = false, provider = 'deepseek', model = 'REPLACE_WITH_VALIDATED_MODEL', reserve_cents = 100
where singleton;
-- 校准和验收完成后才单独启用，示例100分不是实际模型报价。
```

## 本机使用 DeepSeek

**零费用验证。** 在项目目录运行 `./scripts/local_backend.ps1 -Command test-ai`。两户虚构家庭通过本机验证码登录。第一户依次取得错题分类、相似题和周报，达到每月 3 次上限。家长把上限调至 5 次后，第四次请求收到模拟的内容审核拒绝，重复提交会读回同一回执。测试设置每次预留 0.25 元，此时 1 元预算已用完，第五次请求在调用模型前被拦住。第二户保持 AI 关闭，尝试发送后用量仍为零。上述金额均为测试数据，模型服务只连接本机，实际费用为 0 元。[本轮验证记录](../build/family-ai-budget-20261202/deepseek-budget.log) · [完整联调脚本](../scripts/test_ai_gateway_integration.mjs)

日常试用执行 `./scripts/local_backend.ps1 -KeepData` 即可启动服务，AI 网关默认关闭。已配置 GoTrue、PostgREST、PostgreSQL 和 Deno 的环境也可运行 `npm run test:ai-integration` 复验。[本机试用](LOCAL_DEBUG.md) · [DeepSeek 官方 Responses API](https://api-docs.deepseek.com/guides/responses_api/)

错题分类、相似题和周报在发送按钮附近显示结果。出现「本次发送未调用模型」时，可按提示继续操作。

| 画面提示 | 家长操作 |
|---|---|
| 家庭 AI 已关闭，或模型服务暂不可用 | 可以继续手工录题、在设备上识别图片或查看统计。有需要时再由家庭管理员开启 AI，或由运行服务的人检查模型配置。 |
| 月次数已用完或剩余预算不足 | 在「AI 与隐私设置」查看本月次数和已预留的金额，再决定调整额度或等下个月。 |
| 原题已更新或本周统计已更新 | 在相似题或周报里点「结束或重新生成」，核对最新题目或数据，再决定是否同意发送。 |

网络中断或只看见「尚未收到处理回执」时，点「核对原请求」即可查询同一编号。服务端可能已接收此前的请求，App 会保留记录供查询。用两户虚构家庭实测时，已改动的原题和周报均在预留额度前被拒绝。[真实登录与本机模型联调记录](../build/family-ai-feedback-20261202/model-local.log)

**将来启用付费调用。** 在启动服务的 PowerShell 7 窗口设置以下参数。示例预留每次 10 分，试用者可按模型价格和实际用量调整。通过隐藏输入读取密钥，只供本次服务使用。

```powershell
$env:LOCAL_AI_PROVIDER = 'deepseek'
$env:LOCAL_AI_MODEL = 'deepseek-flash'
$env:LOCAL_AI_RESERVE_CENTS = '10'
$env:DEEPSEEK_API_KEY = Read-Host -MaskInput 'DeepSeek API Key'
try {
    & ./scripts/local_backend.ps1 -KeepData
} finally {
    Remove-Item Env:DEEPSEEK_API_KEY, Env:LOCAL_AI_PROVIDER, Env:LOCAL_AI_MODEL, Env:LOCAL_AI_RESERVE_CENTS -ErrorAction SilentlyContinue
}
```

家庭管理员在「家庭管理 → AI 与隐私」验证 PIN、启用并设置月次数及预算。模型在错题分类时接收已校对的题干、学科和年级，在周报解读时接收所选日期的汇总统计。实际用量以模型账户账单为准。下次仅用默认命令启动即可关闭本机网关。[DeepSeek 价格](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)

## 验证证据

- 11项新增 Flutter 测试：发送前确认、低置信审核、恢复原题、错误回执、取消失败、PIN 到期、远端关闭、真实 Supabase SDK 请求、输入持久化、定向清理及退出登录。
- 9组新增实际 PostgreSQL 检查：默认关闭、权限、原子领取、两连接并发、预算、版本冲突、过期、导出撤销、取消、错题/孩子/账号删除及共享家庭保留。
- `scripts/test_ai_analysis.mjs` 验证请求最小化、输出约束、安全标签、拒答、响应大小与无付费重试；`scripts/test_ai_edge.mjs` 启动真实 Deno 入口，Auth/RPC/供应商均为本机 HTTP 模拟，未访问真实模型。
- 全量225项 Flutter、177组数据库通过；Dart静态分析无问题；4个 Edge 入口类型检查、现有 PDF/清理/注销 HTTP 回归通过。上述证据不替代云端和真机验收。
