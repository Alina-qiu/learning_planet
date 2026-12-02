# Android 本机联调

在电脑启动本机服务后，可在 Android 模拟器或连接电脑的 Android 手机上打开“学习星球·本机”。工作区已有[本机联调 APK](../build/app/outputs/flutter-apk/app-local-debug.apk)，包名为 `com.learningplanet.learning_planet.local`。[联调 APK 的 SHA-256](../build/app/outputs/flutter-apk/app-local-debug.apk.sha256) · [Android 构建说明](ANDROID_BUILD.md)

想分几天试用同一个家庭，每次启动都使用 `-KeepData`。家庭、任务、账本和私有文件会保存在本项目的 `.learning-planet-trial` 目录。只做一次性演示时，可以省略此参数，每次得到独立的空环境。两种模式都使用测试邮箱、虚构昵称和示例图片。两户家庭分开记录试用结果时，可使用文末的[四周记录表](#四周家庭试用记录)。

这台电脑的 D 盘曾因剩余空间过低而无法保存 PDF，对象存储返回 `XMinioStorageFull`。**首次试用可直接把数据放在 C 盘**。在项目目录用 PowerShell 7 执行下方命令，参数指向一个尚未使用的专用子目录。照片、PDF 和数据库会写入这个目录，后续每次启动都使用同一路径。已有试用家庭请沿用原目录，切换路径会打开另一套试用数据。

```powershell
& ./scripts/local_backend.ps1 -KeepData -TrialDirectory (Join-Path $env:LOCALAPPDATA 'learning-planet-family-trial')
```

## 1. 启动电脑上的服务

当前电脑服务使用迁移 115。已有家庭升级时，在同一项目目录执行 `./scripts/local_backend.ps1 -Command stop`，待服务退出后用原来的 `-KeepData` 命令重新启动。上次如果指定了 `-TrialDirectory`，请继续使用相同路径。升级后打开「金币与 XP 账本」，原有任务的待确认金币也会显示任务名称和日期。首次试用可以录入一张试卷照片，由家长确认标准答案，再切回孩子生成无答案卷。整个流程可以保持 AI 关闭。[本版安装包与家庭试用](../build/family-task-rewards-20261203/DELIVERY.md) · [照片样题](../build/ocr-worksheet-fields-20261203/DELIVERY.md) · [家庭邀请](../build/family-invitations-20261203/DELIVERY.md)

在项目目录打开 PowerShell 7。这台电脑的配套工具位于 `D:\learning-planet-tools`。首次试用先缓存 Deno 服务的依赖，再启动本机服务。

```powershell
& ./node_modules/deno/deno.exe check --config supabase/functions/worksheet-render/deno.json supabase/functions/worksheet-render/index.ts supabase/functions/permanent-cleanup/index.ts supabase/functions/account-deletion/index.ts supabase/functions/ai-analysis/index.ts
& ./scripts/local_backend.ps1 -KeepData
```

看到 `LOCAL_BACKEND_READY http://127.0.0.1:54321` 后，保持这个窗口打开。服务仅监听电脑回环地址。已配置服务依赖的其他系统可用 `node scripts/local_backend.mjs start --keep-data` 启动。要指定数据目录，加上 `--trial-directory <path>` 并将 `<path>` 换成实际路径。

如果看到「错题图片存储服务已启动 60 秒，仍在准备中」，请保持当前窗口打开。启动器会继续等待同一个存储进程，从启动该进程算起最多 120 秒。存储接口返回成功、迁移和其余服务都就绪后才可登录。进程提前退出时，窗口会直接报告错误。

如果首次启动在显示就绪前中断，请在原项目目录重跑同一命令。若数据库已完成迁移，仅最后一次登记文件改名被打断，启动器会核对原数据库的身份和迁移记录，直接继续使用它。若初始化只完成了一部分，启动器会先把已识别且已停止的目录保存在 `.learning-planet-trial/database-interrupted-…`，再重新初始化。如果提示 PostgreSQL 进程锁仍在，请先检查前一个服务窗口和进程。[中断恢复验收](../build/local-storage-startup-20261201/recovery/verification.json)

## 2. 打开模拟器并安装 APK

在另一个 PowerShell 窗口启动这台电脑已有的 Android 36 模拟器，等待系统桌面出现。使用已开启 USB 调试的手机时，可直接进入下一步。

```powershell
$env:ANDROID_HOME = 'D:/learning-planet-tools/android-sdk'
$env:ANDROID_AVD_HOME = 'D:/learning-planet-tools/avd'
& D:/learning-planet-tools/android-sdk/emulator/emulator.exe -avd learning_planet_api36 -port 5580
```

在项目目录另开终端，确认设备序号，配置端口转发并安装。下面使用 `emulator-5580`，手机使用 `devices -l` 列出的序号。

```powershell
$adb = 'D:/learning-planet-tools/android-sdk/platform-tools/adb.exe'
& $adb devices -l
& $adb -s emulator-5580 reverse tcp:54321 tcp:54321
& $adb -s emulator-5580 install -r ./build/app/outputs/flutter-apk/app-local-debug.apk
```

看到 `Success` 后，在设备上打开“学习星球·本机”。USB 断开或设备重启后，可重新执行上面的 `reverse` 命令。

## 3. 登录并创建测试家庭

在「学习星球·本机」输入 `parent@example.test`，点「发送验证码」。App 会显示含有当前测试地址的取码命令。在电脑打开第二个 PowerShell 窗口，进入本项目目录后运行它。使用其他地址时，命令中的邮箱也会随之改变。

```powershell
& ./scripts/local_backend.ps1 -Command mail -Email parent@example.test
```

把 8 位验证码输入 App，点“验证并登录”。在“创建家庭”页填写家庭名称和孩子昵称，核对年级，按需填写教材，点“创建并开始”。看到创建成功回执后，点“查看已创建的档案”进入冒险大厅。首次设置家长 PIN 时，在“更多”中选“进入家长模式”，输入自己的 4 至 6 位数字 PIN，点“验证”，再点“确认设置”。可用其他 `@example.test` 地址试用不同账号，测试邮件由电脑本机接收。

第一次试用时，从大厅点「首次使用 · 继续设置」，按提示选择奖励规则、角色和伙伴，再创建孩子今天可以开始的任务。如果已经排了一项明天的任务，引导里会出现「创建今天的任务」。退出家长模式后，让孩子在大厅打卡。普通任务最低有效时长为 0 时，可点「直接完成」。要记录实际学习时间，可点「开始」，结束时再点「完成」。联网后可在钱包核对这次打卡的金币和 XP。

要在同一台电脑上试用两个独立家庭，给每家使用不同的 `@example.test` 邮箱，各自登录并创建家庭、设置 PIN。打开另一家前先在 App 退出当前账号，也可以使用另一台已连接这台电脑的测试设备。每次读取验证码时传入对应邮箱。

「家庭成员与邀请」用于让另一位家长加入**同一家**并共同管理孩子。两个同学家庭要各自保留题目、任务、照片和奖励时，分别创建即可。异地家庭需要共同可访问的后端，电脑回环地址只供本机或转发到这台电脑的设备使用。

管理员填写对方的登录邮箱后，已登录的家长可在「创建家庭」页或首页「更多」点「检查家庭邀请」。原家庭的孩子仍显示在首页，点「切换孩子」可进入新家庭。超过 7 天后，管理员要先在原邀请上点「续期7天」并确认。[家庭成员操作](FAMILY_MEMBERS.md)

在「家庭与孩子 → 错题原图保留期限」可查看本家庭的设置。新家庭和已有家庭都默认长期保存错题原图。管理员验证 PIN 后可选 30、90 或 365 天。缩短期限时会再次提示，因为现有原图也按首次上传的时间计算。已保存成题的到期原图会在电脑服务运行时清理，裁切处理图、题目和复习记录继续可用。每户可以各自选择，AI 关闭时也可使用。[原图清理规则](PERMANENT_CLEANUP.md#按家庭设置原图保留期限)

要试一遍孩子录题和家长判题，可从错题本导入这张自制练习单，点「设备端识别 / 重试」。对照原图核对算式的乘号、图片中的作答 18 和批注「先乘后加」，逐项勾选后点「保存给家长确认」。家长进入待确认记录，把标准答案设为 20。回到孩子的「今日复习」答 18，可看到判错结果。整套步骤在 AI 关闭时也能使用。[练习单](../build/classroom-worksheet-20261202/ocr/classroom-math.png) · [本机试录结果](../build/classroom-worksheet-20261202/device/approval.json)

## 4. 结束本次试用

在项目目录运行以下命令可以查看状态或结束试用。使用 `-KeepData` 时，电脑保持唤醒、服务窗口保持打开即可跨日运行。即使退出手机 App，电脑也会继续生成到期复习任务、处理账号注销等后台作业。本机凭据沿用创建试用时确定的到期日。

服务就绪后立即检查排程、复习、奖励、孩子导出、组卷和删除队列，此后每分钟检查一次。如果排程遇到数据库锁，其他队列仍能工作，下一分钟会重试排程。同一项作业已有调度请求在运行时会跳过该次检查。家长收件箱的已读回执超过 90 天后会在每日清理时移除，过期的推送注册也会按各自的保留规则处理。

服务停止或电脑重新开机后，再用 `-KeepData` 打开同一项目即可恢复。若 App 要求重新登录，使用原测试邮箱即可回到已有家庭。省略 `-KeepData` 的一次性演示最长运行 24 小时，重开后需要重新获取验证码并建家庭。

```powershell
& ./scripts/local_backend.ps1 -Command status
& ./scripts/local_backend.ps1 -Command stop
```

## 备份和恢复电脑上的家庭试用

要换目录或换电脑继续使用同一份持久试用数据，由运行服务的人操作。下面的步骤已在同一台 Windows 电脑的两个独立目录间验证。

1. 在每台使用中的手机上确认需要保留的离线记录已同步。回到源电脑，在项目目录执行 `& ./scripts/local_backend.ps1 -Command stop`，等待服务正常退出。
2. 复制启动时传给 `-TrialDirectory` 的整个目录。如果使用的是默认位置，就复制项目根目录下的 `.learning-planet-trial`。包括隐藏文件在内的完整备份包含所有家庭的账号、私有文件和本机签名凭据，请保存在只有服务管理者可访问的位置。给同学家长查阅单个孩子的记录，可在 App 中导出该孩子的 ZIP。
3. 两个目录都处于停机状态时，通过下方命令逐个核对文件内容和目录结构。将示例路径替换成实际路径；使用默认源目录时可省略 `-TrialDirectory`。工具会给出不一致的相对路径，按提示重新复制并检查。成功后会显示校验过的文件数。
4. 在目标电脑准备相同版本的项目和兼容的本机服务工具。将核验过的副本恢复到一个新的专用目录，用 `& ./scripts/local_backend.ps1 -KeepData -TrialDirectory <恢复目录>` 启动。若恢复到项目根目录下的 `.learning-planet-trial`，可直接执行 `& ./scripts/local_backend.ps1 -KeepData`。启动器会从备份恢复签名配置。
5. 用原账号打开家庭，核对一张错题原图、最近一项完成任务和孩子的余额。已同步的内容可继续使用。手机上尚未同步的数据仍在原设备。

```powershell
& ./scripts/local_backend.ps1 -Command verify-copy -TrialDirectory 'C:\家庭试用' -CopyDirectory 'E:\家庭试用备份'
```

本机演练核对了原登录会话、续期登录、家长 PIN、两份图片文件的实际字节和另一家庭的访问权限。恢复后重放同一条任务完成记录，金币和 XP 各仍只有一笔。[恢复用例](../scripts/test_persistent_storage.mjs)

## 在其他电脑或代码更新后构建

新检出的源码需要安装仓库的 npm 依赖以取得 Deno。按本机集成环境准备 Node 24、PostgREST、GoTrue、Storage 和 MinIO，以及 Android SDK 和 Flutter。用 Node 24 配套的 npm 执行 `npm ci` 并运行 `flutter pub get`，再按上面的步骤启动服务。[本机服务工具](STORAGE_INTEGRATION.md) · [Android 工具和构建](ANDROID_BUILD.md)

修改客户端代码，或在新工作区生成了本机凭据后，在服务运行时执行下面的命令，生成与该服务配套的 `app-local-debug.apk` 和 `.sha256`。工具目录可通过 `-ToolsRoot` 指定，Node 可通过 `-NodeBinary` 指定。

```powershell
& ./scripts/build_local_android.ps1 -NoPub
```

服务的本机凭据位于 Git 忽略的 `.dart_tool/local-backend/credentials.json`，同目录的 `defines.json` 用于构建，`control.json` 用于控制本次服务。保留数据模式另存一份本机签名凭据，执行 `flutter clean` 后重新启动服务仍可使用原联调 APK。需要备份本机试用时，先停止服务，再备份完整的 `.learning-planet-trial` 目录，其中包含家庭文件和签名凭据，请保存在本机私有位置。普通版 `app-debug.apk` 使用独立包名，可查看服务配置提示。

## 联调范围

首次启动应用项目内全部数据库迁移，保留数据模式重启时校验已应用的迁移并补上新增迁移。家庭每天从 00:05 起生成复习，开始前更新到期题单，首次开始后固定题目、顺序和标准答案。Android 模拟器已核对两名孩子的离线打卡、重开、重连、余额及错题的归属。[复习操作](REVIEW_AUTO_COMPLETION.md) · [双孩子与设备验证](../build/child-isolation-20261127/DELIVERY.md) · [迁移与恢复](../build/demo-20261127/DELIVERY.md)

本机默认关闭模型调用。可以用本机模型替身验证三项 AI 流程，目前外部邮件、APNs 和 Realtime 仍需另行配置。将来决定使用真实模型时，服务启动者可在本机单独启用 DeepSeek。[零费用验证与配置](AI_ANALYSIS.md#本机使用-deepseek)

<details>
<summary>先前版本的联调记录</summary>

迁移 074 会关闭已停用通道的注册，将待送达的家长消息交回队列。该家庭仍有已启用的 iPhone 时，可以继续接收。该版已通过 411 项数据库检查和覆盖 7 个历史节点的 18 项升级检查。[074 全库检查](../build/acceptance-20261126/database-checks.log) · [074 升级记录](../build/acceptance-20261126/database-upgrade.json)

2026-11-06完成[实际App自动同步时限验证](AUTO_SYNC_DEVICE.md)：本机APK的前台断网恢复及离线强制结束/重开后恢复，均在30秒内自动发出同步请求，奖励和账本未重复。新增可选54322回环探针；普通联调仍将设备54321转发到电脑54321。探针、后端与模拟器已在验证结束后关闭。

2026-11-06修复[登录与家庭加载恢复](ENTRY_RECOVERY.md)：临时服务重启导致旧账号不可用时，App显示中文恢复提示；可重试，或退出后收取新服务中的验证码。最终本机APK已在API36实际完成错误页、双倍字号、重试、退出和重新登录。服务每次启动仍是空数据库，不恢复上次临时家庭；最新包见[构建记录](ANDROID_BUILD.md)。

2026-11-06最终本机APK完成[家长调账明细实际界面验证](WALLET_ADJUSTMENT_DETAILS.md)：孩子账本、真实PIN后原始说明、家庭时区、双倍字号及退出家长模式后的限制通过，余额与账本ID不变。当前后端包含迁移001–066（共68份），最新安装包摘要见[构建说明](ANDROID_BUILD.md)。验证后服务与模拟器已关闭；启动性能及 Android 和 iPhone 仍待验收。

2026-11-06完成[离线奖励页实际APK联调](OFFLINE_ECONOMY.md)：API36申请、审批、履约、服务断开/进程重启、三个标签缓存及恢复连接自动刷新通过，账本ID不变。Edge冷启动也改用最多60秒的OPTIONS/204就绪检查并记录耗时；Storage首次超时及第二次Edge超时保留在验证记录中。更新安装包及启动性能限制见[构建说明](ANDROID_BUILD.md)。本轮临时服务与专用模拟器在验证后关闭，重新使用需按下文启动。

2026-11-06 补齐[复习记录重开与离线查看](REVIEW_RECORDS.md)，并修复本机 Storage 启动等待和 MinIO 初始化竞争。当时的版本等待 60 秒后会报告最后一次检查状态。当前版本的等待时间见上方启动步骤。[构建说明](ANDROID_BUILD.md)

后续同日已完成[实际App离线复习联调](REVIEW_DEVICE_INTEGRATION.md)，并更新两个APK：修复复习输入被后台刷新打断及同步中心展开状态丢失。完整722项Flutter通过；三题离线作答、重启及恢复连接后入账30金币/30XP。以下首次使用流程的719项计数及旧包摘要为此前独立记录，最新产物见[构建说明](ANDROID_BUILD.md)。

2026-11-05：新增可连接电脑本机真实服务的调试包，不需要先创建Supabase云端项目。API36模拟器已经使用原 `main.dart`、实际验证码、家长PIN及加密本机存储，完成登录、建家庭、首次引导、创建任务、孩子开始/完成任务及应用重启。任务获得25金币和20XP，重启后重新同步仍保持相同余额与完成状态。

## 实现及本轮发现

AppConfig只在显式 `LOCAL_BACKEND=true`、development、debug时接受带端口的 `http://127.0.0.1` 源地址；其他环境继续要求HTTPS。本机模式拒绝外部/LAN地址、URL中的账号密码、路径、查询和片段。Gradle拒绝本机模式的profile/release构建。Android只在debug资源中为127.0.0.1配置HTTP例外，依据[Android网络安全配置](https://developer.android.com/privacy-and-security/security-config)，没有关闭其他主机的HTTPS要求。

服务复用真实Auth、PostgREST、Storage、PG15.19及MinIO；原Deno入口提供PDF生成、永久清理和注销。每分钟运行任务、复习、奖励、导出维护及这三个worker的drain；它是本机调度，不是托管Cron。模型、外部邮件、APNs和Realtime服务未配置。

本机服务启动时及之后每分钟清空已到保留期限的 AI 回复和周报依据，即使模型网关已关闭也会执行。每个 UTC 日期还会清理诊断回执、诊断汇总和家长配置时长，分别保留最近 9 天、90 个 UTC 日期和 90 天。遇到锁等待超时会在下一轮重试。

实际操作发现任务配置页的保存按钮进入系统导航区域：修复前按钮底边2348px，系统导航栏从2274px开始，点击中心会触发Home。ScheduleEditor增加SafeArea后，底边变为2222px，保存成功并创建了真实任务。新增测试在360×800逻辑尺寸、48px导航留白和键盘场景下核对按钮可见范围及保存结果；修复前无键盘场景实际失败（780超过752），修复后通过。

覆盖率检查还修复了Windows目录映射问题：命令入口和LCOV文件映射现在解析真实路径，避免从ASCII junction运行时跳过检查、却返回成功。新增真实目录别名与CLI失败退出检查；覆盖率统计在与Flutter测试相同的工作目录下执行。

## 2026-11-05 首次本机联调记录

- 719项Flutter单元/Widget通过，核心覆盖率6312/6976（90.48%，105个源文件）；257个Dart文件格式及完整分析通过。
- 实际Auth的5项集成回归通过，25次Auth、33次业务请求、7封本机邮件。SQL没有变化，382组数据库沿用上一轮结果。
- 本轮增加1条模拟器首次使用/任务流程，包含安装更新、PIN重验、应用强制结束与重启后的同步；使用实际App入口，没有注入任务或余额替身。
- 服务连续两次启动的匿名构建配置摘要相同、运行ID不同；未授权停止请求返回403，公共入口的邮件读取路径返回404。最终APK另行安装，退出旧服务的失效会话后，用新验证码登录进入“创建家庭”。最终包摘要和完整流程所用包的摘要分别保留，见[构建记录](ANDROID_BUILD.md)。
- 模拟器两次debug冷启动记录为7679ms和7456ms；不满足PRD的真机启动性能验收证据，不能以本机联调通过代替性能达标。

结构化记录位于 `build/local_debug_results/`：`ui-flow.json`保存完整任务流程，`backend-lifecycle.json`保存服务重启核对，`final-apk-smoke.json`保存最终安装包登录核对。日志为 `tmp/local-debug-full-tests.log`、`tmp/local-debug-analyze.log`、`tmp/auth-local-debug-regression.log`、`tmp/schedule-safe-area-before.log` 及构建日志。修复前后和完成任务后的截图为 `tmp/local-debug-task-form-bottom.png`、`tmp/local-debug-task-form-fixed.png`、`tmp/local-debug-completed-home.png`、`tmp/local-debug-restored-home.png`。最早的测试滚动夹具未找到按钮，已修正后复现真实边距失败；启动中的UI层级读取也改为拒绝使用旧文件。

本轮仅在API36模拟器验证；Android 和 iPhone、iOS构建/签名、两台真实设备同步、云端部署和连续家庭试用仍未完成。iPhone不能安装APK，需在Mac环境继续构建与验收。

</details>

## 四周家庭试用记录

自家和同学家可自愿各留一份。按家庭时区划出四个连续、互不重叠的七天，只在实际使用后填数。一家有多名孩子参与时，每名孩子各记打卡，家庭使用和配置用时每周只记一次。分享时只给匿名汇总，表里无需姓名、邮箱、题目或照片。

| 周次与日期范围 | 本周有实际使用（有／无／未知） | 全部实际打卡 | 独立 | 协助 | 未观察 | 全家配置用时（分秒） | 账本未解释差异（笔） |
|---|---|---:|---:|---:|---:|---|---:|
| 第 1 周 | | | | | | | |
| 第 2 周 | | | | | | | |
| 第 3 周 | | | | | | | |
| 第 4 周 | | | | | | | |

- **打卡由谁完成。** 家长碰巧看到时记一笔即可。孩子自行完成打卡记「独立」，家长帮忙操作或补签记「协助」，其余记「未观察」。每个试用周结束并同步后，从家长模式的冒险大厅选孩子，打开「学习报告 → 周报 · 近7天」。如果晚几天补录，点「选择周报截止日」并选择该试用周的最后一天。例如 12 月 9 日补录 12 月 2 日至 8 日的数据，选择 12 月 8 日，点「查看周报」。核对页首七天日期后，按「这段时间完成的任务」中的实际完成时间每个任务计一次，自动复习整次算一项。列表若只显示最近若干项，取其标明的总数。三个分类应加总为该孩子的全部实际打卡。「自主开始率」另按首次开始时的设备模式统计。
- **四周独立比例。** 按孩子分别合计四周打卡数。用「独立 ÷ 全部」作下界，用「（独立＋未观察）÷ 全部」作上界。下界达到 70% 才确认达标，上界低于 70% 才确认未达标，其余为待定。没有打卡或总数不全时保留待定。
- **每周用时和使用情况。** 在同一份周报的「家长配置用时」抄录全家已同步的任务与规则编辑时间，四周逐周核对是否 ≤10 分钟。周报按实际记录的毫秒判断是否超过 10 分钟。显示 10 分 0 秒时可照抄用时及旁边的目标提示。确认本周全家无人编辑可记 0。有编辑但计时不全时记「待核」，已同步用时超过目标的照实记录。每周另记家庭是否实际用过 App，连续四周都有使用记录才确认连续使用。「家庭回访」只观察次日和第 7 日。
- **核对账本。** 在当周结束并同步后，从该孩子的大厅打开「奖励商城与金币 XP → 金币与XP账本」，对照期初余额、期末余额和当周明细，核对可用金币、冻结金币和 XP 的变化。若两笔兑换金额相同，验证家长 PIN 后分别点开流水，按申请编号、奖励名称和处理说明核对。只填核对后仍解释不了的差异笔数，已核对且相符填 0，尚未核对留空。[操作说明](WALLET_ADJUSTMENT_DETAILS.md)
