# 本地真实 PDF 生成与清理验证

孩子可以从预览页将自己的无答案卷保存为 PDF、打印或分享。导出含答案或解析的卷时，家长授权须在操作时有效。每次打开系统面板前，App 都会重新下载并核对 PDF。切换账号、切换孩子或家长授权到期时，App 会取消仍在等待选择的导出。

Android 的「下载保存」使用系统文件选择器，可给练习卷命名并选择保存位置。iPhone 使用「文件」导出副本。点「打印」后，App 将原始 PDF 交给系统，优先选择 A4 纸，并按预览第一页选择横向或纵向。可用纸张取决于打印服务，用户可以在系统面板改选。用户已确认保存或交给其他应用的副本由接收方管理。[Android 导出实现](../android/app/src/main/kotlin/com/learningplanet/learning_planet/WorksheetDocumentOutput.kt) · [iOS 导出实现](../ios/Runner/WorksheetSystemOutput.swift)

在「生成历史」删除练习卷后，即使切走页面、重新启动或第一次确认回执丢失，仍可以回来查看原清理任务。家长可重试自己发起的单卷清理。若由另一名家长发起，页面会提示由对方重试。如果卷子已随整道错题进入批量清理，可以到错题本查看原任务。等待生成进程释放文件时，页面会继续显示排队进度。

「生成历史」每五秒检查一次进行中的试卷。一次状态读取耗时超过五秒时，页面会等它返回，手动刷新也会沿用正在读取的结果。用每次七秒的回执复验，文件就绪后可以点「预览 / 导出」，页面随后停止轮询。实际 PDF 服务另外生成了混合练习和拼音练习，共三页。[慢网络页面回归](../build/classroom-worksheet-20261202/worksheets/result.json) · [本机服务与两份样张](../build/classroom-worksheet-20261202/worksheets/final/result.json)

## 从错题本或拼音词库按筛选组卷

在迁移 115 的本机环境中，同一个家庭选了两道题，先给“银行”写拼音，再做 12 + 8。孩子自行下载的一页练习卷只包含题面、语境和作答空间。申请带答案的卷时，服务端要求家长 PIN，未验证前生成记录为零。家长验证后下载的 PDF 保留了相同题序，第二页列出拼音、数学答案和解析。结束授权后，孩子下载入口也无法取回家长卷。[孩子无答案卷](../build/family-task-rewards-20261203/worksheets/孩子练习卷.pdf) · [同题家长答案卷](../build/family-task-rewards-20261203/worksheets/家长答案卷.pdf) · [权限和逐页核验](../build/family-task-rewards-20261203/worksheets/pair-verified.json)

试卷按勾选内容生成。一道含 3,596 字解析的错题，单选题目可得到一页作答卷，单选解析会另排三页。两种文本提取工具均从成品中逐字还原了 80 段解析。生成器受每份 1,000 页和 20 MiB 的发布上限约束。[题目样张](../build/classroom-review-20261202/pdf/local-service-short-question.pdf) · [解析样张](../build/classroom-review-20261202/pdf/local-service-long-explanation.pdf) · [验证记录](../build/classroom-review-20261202/pdf/verified.json)

**孩子组卷。** 从「错题本与拼音复习」点「选题组练习卷」。在错题或拼音词条下勾选「选入练习卷」，切换标签、学科或搜索词后可以继续选，一份最多 100 题。点底部「查看练习卷」可上下移动、移除题目，或返回继续选题。孩子在 App 内能看到题干和拼音练习语境。点「生成无答案 PDF」后，孩子可直接预览，再用「下载保存」「打印」或「分享文件」把原始 PDF 交给系统。孩子版服务端只取已选题面的快照，拼音按看词写拼音出题。

孩子可以按住题目上的拖动手柄进行排序，也可以使用上移和下移按钮。点「生成无答案 PDF」时，本机会先把本次申请编号和已排序的题目编号写入当前账号的加密数据库，再向服务端提交。即使 App 在提交回执到达前退出，也可以重开错题本，点「继续上次的无答案卷」，沿用原编号查询或重试。需要另做一份时选「新建无答案练习卷」。每个账号在这台设备上可找回每个孩子最近提交的一份卷，文件到期或已删除时，App 会提示重新选题。[组卷恢复与清理验证](../build/worksheet-recovery-20261202/DELIVERY.md)

**含答案或解析的卷。** 选「请家长设置答案和解析」，家长输入 PIN，核对题序后勾选所需内容。取消 PIN 可继续编辑。回到孩子预览时，本机锁回孩子模式；若当时离线，服务端授权仍有原定的到期时间。[孩子自主导出及家长操作](../build/child-pdf-20261202/DELIVERY.md)

**家长直接组卷。**

1. 在错题本或拼音词库选好科目、掌握状态、归档状态或关键词，打开「A4组卷与PDF」。页面会沿用当前标签和筛选条件，包括刚输入的关键词。
2. 逐题勾选，或点「选中已加载的筛选结果」。每类题目按 50 条一页读取；要选后面的题，先点「继续查看」加载下一页。换筛选、翻页或改选另一类题目时，已选顺序会保留。每份卷最多 100 题。
3. 在已选列表拖动调整顺序，指定是否包含题目、答案和解析，点「生成服务端 PDF」。到「生成历史 → 预览 / 导出」查看成品。点「下载保存」时会复查当前孩子与家长授权，并核对文件与预览一致。

本机用虚构题目生成了两份样张。竖版按「绿水 → 数学加法 → 银行」排序，答案和解析在第二页；横版拼音默写只含题目，例句遮住了要填写的词语。三页均已目视核对。[混合练习与参考答案](../build/worksheet-picking-20261201/pdf-final/local-service-mixed.pdf) · [横版拼音默写](../build/worksheet-picking-20261201/pdf-final/local-service-pinyin.pdf) · [本机验收](../build/worksheet-picking-20261201/DELIVERY.md)

## 复制题目和答案

用新版生成练习卷后，可以从 PDF 复制混排的算式、中文和带声调的拼音。旧版样张中的 `ORBIT 11 + 7 = ?` 显示正确，但在部分阅读器复制时会丢失数字或出现无关汉字。新版为实际绘制的字形记录对应原文，还能区分 `fi` 两个字母和单个连字 `ﬁ`。同一份两页样张用两种独立的文本提取工具核对，题面、答案和解析中的数字及拼音均正确，按相同分辨率渲染的两页与旧版逐像素一致。[新练习卷](../build/local-restore-worksheet-20261201/pdf/v4.pdf) · [提取与页面对照](../build/local-restore-worksheet-20261201/pdf/comparison.json)

迁移 091 的 `a4-v4` 引入可复制文字。当前部署配套使用迁移 101 和 `a4-v5` 渲染器，新建试卷和重新领取租约的任务使用新版。仍有效的旧租约可继续完成，历史中已发布的文件仍可读取。[迁移 101](../supabase/migrations/202612020101_worksheet_long_explanations.sql) · [历史文件和租约测试](../scripts/test_worksheet_version_cases.mjs)

## 2026-11-27 拼音题页与答案页

家长录入带声调及相同调号的拼音时，此前的练习卷可能给同一音节的两个元音各标一次声调。现在录入 `hǎo3` 会印成 `hǎo`，录入 `lǜ4 shuǐ3` 会印成 `lǜ shuǐ`。看拼音写词语的题页和给词语写拼音的参考答案共用这条规则。[拼音回归](../scripts/test_pinyin_worksheet.mjs)

本机从家长会话保存“绿水”并发起组卷，通过 Deno 和私有 Storage 生成文件，再由 Flutter 下载。两份 PDF 共三页，已逐页检查拼音和田字格。题页遮住语境中的汉字答案。下载文件与 Node 对相同题目快照生成的文件逐字节一致。3 项客户端检查和 4 组服务流程通过，包含上传失败重试、成功回执丢失和过期文件清理。[联调回归](../scripts/test_worksheet_integration.mjs) · [本机样张与摘要](../build/demo-20261127/worksheet/local-service-pdf-validation.json)

该版本使用迁移 076 和 `a4-v3` 渲染器修正声调。[迁移 076](../supabase/migrations/202611270076_worksheet_pinyin_tones.sql)

## 2026-11-05 本机联调记录

2026-11-05：实际 Flutter Repository 的3项检查和4组服务流程通过。GoTrue、PostgREST、原Deno入口、Storage与MinIO共同运行，执行13次Auth、88次业务、20次Storage请求，接收2封本机合成邮件。日志为 `tmp/worksheet-integration-latest.log`。本结果覆盖本机服务，不代表云端或真机验收完成。

## 修复的组卷失败

生成器已经输出 `a4-v2`，但迁移015的数据库默认值仍为 `a4-v1`；可信完成接口严格比较版本，因此实际PDF上传后被拒绝，任务最终显示 `PDF_GENERATION_FAILED`。原SQL测试和worker替身也写死v1，未发现这一差异。真实服务失败日志保存在 `tmp/worksheet-first-service-failure.log`。

[迁移065](../supabase/migrations/202611050065_worksheet_renderer_version.sql)将新任务默认版本设为v2，并在领取新租约时升级旧queued/failed任务及租约已过期的running任务。已生成的文件和仍有效的旧租约保留原版本；原工作进程可使用v1完成，后续重试仍使用原组卷ID、题目快照、路径和保留期限。完成接口继续检查版本、租约及文件元数据。新增7组数据库检查，并让既有测试读取实际生成器的版本常量，避免再次漂移。

部署时需要同时安排迁移065与当前worksheet-render入口；版本不匹配期间仍会拒绝完成，失败任务可在部署完成后重试。本轮没有部署到任何云端项目。

## 验证范围

| 场景 | 实际证据 |
|---|---|
| 排序与快照 | 先冻结“绿叶→数学→银行”，再修改原数学题；生成文件仍是原顺序、原题干和答案20 |
| 中文与拼音 | 竖版练习及答案共2页，横版拼音默写1页；含lǜ yè、yín háng，反向默写不泄露汉字答案 |
| 预览与导出 | 实际App仓库重复下载得到相同字节，PDF头、大小、SHA256与服务端一致；Deno文件与同快照的Node渲染结果逐字节一致 |
| 上传失败与重试 | 代理阻断上传，任务失败且无S3残留；按原ID重试成功，尝试次数2，总组卷数仍为2 |
| 成功回执丢失 | 数据库完成事务提交后，代理将一次成功回复改为503；worker重读已完成状态，文件保留且不重复生成 |
| 私有访问 | 另一个真实账号不能读取历史、下载文件或发起生成；普通家长不能调用可信drain |
| 保留期 | 将本轮合成文件的expires_at提前，验证鉴权下载拒绝；可信drain移除实际S3文件，旧签名链接失效，另一文件保持可读 |
| 源题删除 | 删除数学题后关联组卷进入deleting，禁止重新生成；清理后PDF、Storage元数据及题目/答案快照全部移除，旧签名链接失效 |

使用PG15.19、PostgREST16.2、GoTrue2.196.0、Storage1.72.1、MinIO和Deno2.9.6；加载70份Auth、68份Storage及67份应用迁移。服务准备沿用[Storage集成说明](STORAGE_INTEGRATION.md)。原Edge入口通过回环引导运行，使用固定Supabase JS2.99.1及真实服务接口；未运行Supabase Edge Runtime容器。

服务端临时密钥仅交给本机Node/Deno，Flutter收到普通用户会话和anon key。所有服务绑定127.0.0.1，测试账号使用example.test，不连接托管项目或外部邮箱。测试结束服务关闭，S3对象和Storage元数据均为0；本机输出保留两份合成样张供检查。

## 样张与排版检查

- `output/pdf/local-service-mixed.pdf`：6607306字节，A4竖版2页，题目页及独立参考答案页。
- `output/pdf/local-service-pinyin.pdf`：6607276字节，A4横版1页，拼音默写及每题两行田字格。
- `output/pdf/local-service-pdf-validation.json`：当前生成文件的页数、大小、SHA256及渲染版本；每次运行使用新快照，摘要不固定。

Poppler将全部3页渲染到 `tmp/pdfs/real-service/`，逐页目视检查通过：无缺字、声调丢失、遮挡或越界，题目与格线同页。pypdf核对真实文件中的中文、声调、答案开关和题目顺序；pdfplumber核对所有文字位于至少12mm页边距内，结果保存为 `text-validation.json`。本机控制台第一次打印中文使用非UTF8编码，改为Python UTF8后检查通过；文件本身无乱码。

## 运行与剩余验收

按Storage说明设置 `POSTGREST_BIN`、`GOTRUE_BIN`、`STORAGE_SOURCE`、`MINIO_BIN`，安装Flutter后可设置 `FLUTTER_BIN`。Node24在PATH时执行：

```sh
npm run check:edge
npm run test:pdf-integration
```

主脚本为 `scripts/test_worksheet_integration.mjs`，客户端夹具为 `scripts/fixtures/worksheet_client_test.dart`。CI的storage-integration作业已加入该命令及两份PDF/摘要文件的产物保存；已完成本机YAML解析，远程Linux作业尚未运行。

本轮382组数据库、8项PDF worker、两入口Deno类型检查、完整Flutter分析（33.7秒）、256个Dart文件格式及补丁检查通过。714项Flutter单元/Widget及90.47%核心覆盖率沿用此前记录，不将3项服务集成计入或冒充重新执行全量测试。业务变更在SQL，普通APK未重建，仍未配置Supabase。

集成夹具曾将PG bigint字符串与文件长度数字直接比较，已修正类型转换；失败日志保留为 `tmp/worksheet-fixture-byte-size-failure.log`。Flutter分析首次在中文路径下发生LSP消息解析异常，改在已有ASCII路径映射下运行通过；日志保留。这两项是测试环境问题，与上述真实版本缺陷分开记录。

仍需云端HTTPS/网关、迁移与Edge部署、真实Cron及30天保留期限、Android 和 iPhone 打印分享、设备缓存和iOS构建验收。提前设置合成任务过期时间验证的是清理规则，未实际等待30天；签名链接在物理删除前仍受原有效期约束。
