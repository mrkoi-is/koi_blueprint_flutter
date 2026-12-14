# 性能诊断与回归

在生成项目根目录执行。Flutter 在工作区根目录运行，其他蓝图开发时进入 skeleton。离线判定器需要 Python 3.11 及以上，Python 服务本身按仓库要求使用 3.13 以上。

## 日常使用

- `python3 -B scripts/performance/check.py` 从本地变化选择日常检查、场景反例和合成压力检查。无法判断范围时扩大检查。可传 `--paths src/core/api/client.ts` 复验规则。实际业务负载和平台验收单独执行。
- `python3 -B scripts/performance/diagnose.py client.json server.json` 合并本地快照。可用 `--trace` 选择操作。按来源排序，不把不同设备的时间戳直接相减。需要分清等待、重试和并发，不能累加相互包含的时间。
- `python3 -B scripts/performance/gate.py compare current.json --proof current.proof.json --registry registry.json --baseline before.json` 按场景检查每轮 P95 和持续退化。退出码 0 为达标，1 为失败，2 表示不可判定。传入的原始报告和基线必须由同一协议采集。
- `python3 -B scripts/performance/check.py --acceptance --current current.json --proof current.proof.json --registry registry.json --baseline before.json` 对当前指标执行本地检查及双门槛检查。缺证据时退出 2。历史登记文件是必需的基线输入。每种场景、设备和构建模式单独执行。平台运行记录必须由采集方保管和复核，工具只校验关联和完整性。

## 接入点

| 平台    | 入口与归属                                                                                                                                               |
| ------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Flutter | 应用 core 的 AppPerformance.recorder。自动统计首屏构建与 UI、光栅较慢一侧。业务调用可用 measure 传递跟踪头。内存压力时降低采集，销毁宿主时调用 dispose。 |
| Vue     | core/observations 的 observations 记录路由、挂载、可用的长任务和事件。API 客户端加入请求标识。                                                           |
| uni-app | bootstrap/container 的 appServices.perf，记录启动、显隐、首页加载和请求。H5 与小程序单独取证。                                                           |
| Python  | app.state.performance。ASGI 请求和 SQL 执行使用同一操作标识。状态只在当前进程内共享。                                                                    |

使用记录器的 `snapshot()` 导出当前进程的有界内存快照，序列化保存在本地。按需接入集中接收器时，Flutter、Vue 和 uni-app 使用 `connect(sender)`，Python 设置 `recorder.sender`。传入异步批量发送函数，接收端按 id 和 span 去重。不要用被测请求通道反复发送自身的监测数据。独立通道应限制超时并在关闭前调用 `flush()`。未配置回调时没有上报。默认保留内存快照，退出前需主动导出，跨进程或重启后的存储由宿主接入。

事件字段为 schema、id、span、action、atMs、durationMs、outcome。id 对应 X-Koi-Trace，span 标记一次独立尝试。action 只用稳定操作名。汇总全量计数与抽样明细分开，导出中不写请求正文、SQL 文本或路径。诊断采样阈值属于初始参数，不是统一验收目标。

## 复核步骤

1. 固定实际数据规模、冷热条件、构建方式和触发节奏。分别统计发出、成功、已取消、失败、已拒绝和在途的数量。先验证发生器没有降速。
2. 对同一场景分别采集轻量计分轮和诊断轮。用开关对照测量 CPU、内存、写入、网络和业务耗时。在触发异常与恢复时核对首个样本、最严重样本、聚合及丢弃计数。
3. 检查首步响应、正确结果、错误与退出清理。若总分位数正常但首步慢，单独按操作计分。用固定总量的不同文本形状、无关状态变化或后端延迟区分不同原因。
4. 每项指标使用独立场景记录。参考此目录 test_gate.py 的 sample() 输入，测试阈值只用于反例。生产数据不要从测试生成。每轮 timesMs 只放成功值，失败等状态分别计数。未确认完整性或资源达标时不得填 true。
5. 比较目标和基线。以当前规则的 maxMs 为成功样本 P95 上限，各轮中位数或 P95 超过旧版的相对容忍、噪声和最小增量三者最大值时计慢。任意连续三轮中至少两轮慢，判持续退化。实际验收还需查看场景特有结果，不能用该时延项替代全部检查。

## 原始证据与登记表

验收输入升级为第 2 版。每个事件需有当前批次内唯一的 id、相对本轮起点的 startMs、endMs、outcome、correct。每轮记录 planned、complete 与实测 resources。单轮附带的 conditions 或同名环境字段须与批次一致。事件按实际开始顺序提供。采集端必须保留失败、取消、拒绝和未完成操作，不能只保存成功请求。测试文件 test_records.py 提供可运行的协议示例，夹具数据不能用于项目验收。

- conditions 固定 scenario、revision、version、platform、device、build、network、dataset、procedure、clock、metric、cold、concurrency、rate 和 rule。rate 以每秒计划操作数计。每轮从时刻 0 按固定间隔派发，迟发超过一个计划间隔计入 maxLatePct。非固定到达率场景需另外定义规程。
- rule 包含 maxMs、minDeltaMs、regressionPct、noisePct、maxLatePct 和 resources。资源限值至少包括 cpuPct、rssMiB、networkBytes 和 writeBytes。各轮 P95 必须达标。中位数与 P95 的波动分别检查，任一超过容忍值需复测。若有计划取消，提前登记 expectedCancelled。
- 独立维护 registry.json 的 scenarios 对象。每个条目包含 stableId、origin、ruleDigest 与 workloadDigest。提前用 gate.digest 对获批规则求摘要，用 records.workload 对获批试验设计求摘要。仅项目所有者定义的新场景标为 new，既有工程为 existing。重命名保留 stableId 和历史字段。不同设备或构建模式按独立试验条件管理。严禁根据当次结果倒推门槛。
- 证明只校验来源记录之间的一致性。保管登记表、原始事件及审批人的身份核实由项目负责。工具无法独立证明硬件来源。旧格式缺事件时保留记录，性能结论阻塞。

```sh
python3 -B scripts/performance/gate.py extract events.json --output current.json
python3 -B scripts/performance/check.py --acceptance --current current.json --proof current.proof.json --registry registry.json --store history
python3 -B scripts/performance/check.py --acceptance --current next.json --proof next.proof.json --registry registry.json --baseline history/search/000001.json
```

第一次使用时仅对无历史的 new 场景自动建档。至少三轮稳定、资源和体验通过才返回 INITIAL，相对退化为 NOT_APPLICABLE。后续比较必须传入对应的最新批准记录，缺记录或条件不符时保持 BLOCKED。使用 gate.py compare 时提供相同的 --proof、--registry 和 --baseline。platform 与本次性能结论同步，首次达标建档时 platform 为 PASS，performance 为 INITIAL。local 仅表示判定工具自检，产品功能测试单独记录。示例中的 search 是 stableId，next.json 要先对第二版原始事件执行 extract。

重建只能使用 `python3 -B scripts/performance/gate.py register current.json --proof current.proof.json --registry registry.json --store history --approval approval.json`。审批单包含 stableId、fingerprint、approvedBy、approvedAt、reason。重建保留旧记录，不能补作历史比较。退出 1 表示失败，2 表示缺证据或条件不符。

## 蓝图升级与恢复

先按原参数从可靠版本分别生成两个工程并核对生成日志、版本和定制项。生成方在干净的输出目录执行一次 seal，独立保存输出的版本和摘要。不能用当前业务文件补造来源。没有可信来源时停止应用。命令在新蓝图的脚本所在项目根执行，示例目录彼此独立。

```sh
python3 -B scripts/performance/migrate.py seal --source old --version old-v1
python3 -B scripts/performance/migrate.py seal --source new --version new-v2
python3 -B scripts/performance/migrate.py preview --base old --source new --project copy
python3 -B scripts/performance/migrate.py apply --base old --source new --project copy --plan-id "$PLAN" --backup backup
python3 -B scripts/performance/migrate.py resume --base old --source new --project copy --plan-id "$PLAN" --backup backup
python3 -B scripts/performance/migrate.py rollback --project copy --backup backup
```

PLAN 使用预览返回的 planId。预览核对两端清单及文件，应用时再次验证。conflicts 需合并后重新预览；retained 是保留项，包含锁文件、历史基线以及新版缺失的文件，依赖或移除需求单独复核。resume 只用于中断恢复，rollback 只用于退回。应用后和回退后都要执行项目的业务测试。应用后的额外本地改动必须先处理。升级不会代替数据库迁移。

## 宿主与压力测试

- Flutter 用 AppPerformance.beginWindow 和 endWindow 传入引擎单调时钟的起点及排他终点，独立提供应到帧数。排空时等待终点之后的下一次帧回调，超时、缺帧、未知预算或乱序时不输出达标比例。UI 和光栅超时分别统计，同一帧重叠只计一次。
- Vue 与 uni-app 发送器限时两秒并退避重试。更换发送器会隔离旧回调，接收端须按 id 与 span 去重。调用 connect 不传发送器表示断开并清空等待队列。本地采样仍保留。发送器自行取消底层请求，不能把超时当作服务器未收到。
- Python service_load 的迟发预算默认是 0。超过任何一段的预算均标记 BLOCKED 并退出 2。存在失败时退出 1。业务约定其他容忍度时在测试前以 --max-late-pct 固定。不得根据当前结果放宽。

## 设计和故障复核

每个高频场景安排一个责任模块和一位负责人，保留稳定标识、版本、别名、输入节奏、上限、正确结果、首反馈、稳定结束与取消语义。检查单次工作量、每秒次数、并发限制、阻塞和排队时长、溢出策略、持久化次数、可见范围和退出清理。缓存键必须覆盖身份和数据版本，切换身份后不得回写旧结果。先分离输入到达与消费者积压，再检查最贵的一次工作。保存旧值与回退命令。

默认每 16 次正常事件抽样一次。异常保留前 8 条与后 4 条上下文，导出快照还包含最近 8 条事件，按来源、追踪号与跨度去重。该窗口不加入上报队列。最多 128 条明细，64 类异常和 64 条待发送记录。连续 4 次异常时按类型合并，缓冲区有空间时保留各类最初三例，后续每 32 例再取样，连续 32 次进入受限模式，显式压力信号也可触发。连续 8 次平稳后进入恢复，16 次后恢复常态。抽样和丢弃不能抵消失败。远端回调使用独立限时传输，整批确认后返回，部分失败按整批重试并在接收端去重。

- Flutter 首滑分别计开始通知到首次非零位移、框架帧回调和滚动结束。通知观察只覆盖实际冒泡的事件。首步回调不代表显示屏呈现，需另用 Profile 和设备帧证据验证。
- Python 在骨架或生成项目执行 `make service-load`。测量内存 SQLite 小表和大表在开关观测时的服务耗时、实际吞吐和发出延迟。先检查 deliveredOnTime。进程内结果不能替代真实网络、独立压力源或生产数据库。db.held 记录借出连接到归还的时间，不推断等待时间。

## Skill 盲评

用独立标注的未公开题和冻结环境，各栈分开执行。三组键为 control、current、candidate。每组回答数组包含 case、repeat、context 和 text。context 为去除待评 Skill 差异后的环境标识，至少重复两轮。管理员另外保存模型、输入、耗时、费用和触发记录。

第五轮起，正式分卷还要求每条回答给出 author、model、tools、budget 四个稳定标识和实际 tokens、elapsedMs、cost。成本按试验统一币种填写，可为零。匿名卷不附这些字段。分卷后将命令输出的 seal 字段交给独立管理员离线保管，揭盲时作为环境变量 SEAL 传入。不从待核验的文件临时重算该值。旧格式须从原始记录补齐，不能补造独立证据。环境、评分人及未公开题是否独立仍须由评审组织者确认。工具校验不能替代这一步。

1. 执行 `python3 -B scripts/performance/blind.py --runs runs.json --papers papers.json --key private.json`。仅把匿名答卷和独立判据给评审者。
2. 独立评分数组逐项记录 id、reviewer、evidence、severe 布尔值，及 localization、precision、recall、restraint、preservation 五项 0 或 1 的判定。每项判断依据须事先固定，分别对应定位、误报控制、覆盖关键问题、避免过度优化和既有能力保留。
3. 执行 `python3 -B scripts/performance/blind.py --reviews reviews.json --source-runs runs.json --seal "$SEAL" --papers papers.json --key private.json`。候选有严重误判、总分任一项退化或任一题任一指标低于两组对照中的较好成绩时失败。各题分数不能相互抵消。工具不证明评审独立性，揭盲前由评审负责人核验题目隔离、身份和评分记录。未完成时不得替换现有 Skill。

## 本地跨进程归档

将 `snapshot()` 的 JSON 文件导入 `python3 -B scripts/performance/archive.py recordings.db search v1 --import-file local.json`。数据库最多保留最近 32 个不同的场景、版本、内容组合，单个文件限制 1 MiB，导入时检查汇总、版本和单位。退出应用前未导出的事件仍只在内存中。不要把归档放进版本库。

用 `python3 -B scripts/performance/archive.py recordings.db search v1` 取回最近一份原始快照。加 `--compare v0` 并列展示两版采样时间线。汇总计数以 total 为准，Python 的 sumUs 和 maxUs 用微秒，其余 sumMs 和 maxMs 用毫秒。观察性快照不替代完整计分轮。读取失败先保留原文件，检查磁盘容量、目录可写性和版本号，再导入到新库。

## 服务端异步任务

Python 骨架提供 `await app.state.jobs.run(operation, timeout=2)`。传入创建可取消异步工作的函数。默认单事件循环最多 4 个执行和 16 个等待，时限包含排队。超过上限时以 Overloaded 拒绝。运行中的同步阻塞调用需要由实际执行器限制，并验证真实退出。异步任务取消不代表外部工作一定停止。含副作用操作不自动重试。

## 蓝图升级入口

在对应蓝图仓库根目录执行以下命令之一。入口只在首参数为 --performance-upgrade 时才转入三方升级流程。将 --help 换成上文 migrate.py 后的子命令及参数即可。已生成项目也能直接运行 scripts/performance/migrate.py。旧项目缺此脚本时，使用新蓝图的入口操作项目副本。需提供与旧版、新版相同业务名和生成参数的两个独立输出，排除应用本地的构建产物。单独检查 retained 中的锁文件和上游移除项。

```sh
python3 -B blueprint.py --performance-upgrade --help
node scripts/setup.mjs --performance-upgrade --help
node scripts/upgrade-blueprint.mjs --performance-upgrade --help
python3 -B scripts/apply_skeleton.py --performance-upgrade --help
```

## 工作区基线文件

Flutter 升级保留原来的 .blueprint/baseline 内容，只按 SHA-256 增补缺失的内容对象。出现同名异内容时停止并列出冲突。回退只撤销本次新增且内容未再变化的对象。运行目录中的 Flutter 插件路径记录由本机工具重新生成，不作为升级源。

## 投递异常计数

诊断汇总的 failures 表示上报失败次数。Python 导出的 exportFailures 同步映射到该字段，并保留原字段。exportDropped 表示上报队列丢弃量，dropped 是记录器原有的丢弃统计，二者按原始口径分列。未单独提供上报丢弃量的来源不补造该字段。

## 跨端诊断与早期工程升级

- X-Koi-Trace 沿用 32 位小写十六进制操作标识。X-Koi-Parent 是发起请求的 16 位小写十六进制跨度，X-Koi-Attempt 为 1 至 999 的尝试序号。接收端需允许这些请求头。使用其他后台时先确认跨域配置。无有效标识时本地建立新操作，非法父跨度不记入明细。
- 明细新增 parentSpan、attempt 和 sampleReason。incident、periodic、context、recent 分别说明异常、周期、上下文和近期事件的初始采样原因。诊断器列出未观察到的来源和父跨度。空缺可能是未采集、未发生或窗口淘汰，不能直接归因为服务故障。多个来源、重试及嵌套时间不能简单相加。
- Vue 需要跨异步边界的请求可通过 useTracedApi 取得 headers，随当前请求传入统一客户端。uni-app 的 view.utf8Bytes 仅估算提交的文案，超过 65536 个代码单元记入 unmeasured，平台桥的实际传输量仍须在目标端测量。
- Flutter 早期工程缺 schema 2、来源摘要或受管基线时停止升级，先从已知旧版本恢复元数据。不要从当前工程补造历史。平台实现需要保留基本指标，压力下优先停止详细上报，至少连续 8 次平稳才能进入恢复，16 次才回到正常。
- Python 同步任务用 jobs.run_sync。调用超时或断开后，仍在执行的线程一直占用原配额，退出后才释放。db.acquire 记录连接申请到获得的总耗时，可能包含新建连接。db.noIdle 仅表示申请时未发现空闲连接。db.held 统计持有时间。仓储可用 read_page 显式统计结果物化和行数，不能用 SQL 执行时间替代。
- 在 Python 生成项目中执行 make service-load-isolated OUT=未存在的文件名。固定 3 轮、两种表规模、开关交替、四种负载，使用自建回环端口和内存 SQLite。测试仅显式调用。采用 12 个预连接、预构建请求、分段绝对等待和有界工作线程，保持计划、成功、失败、积压与逐次时间。每段任意调度、发送起始、socket 写入完成或服务处理函数入口迟于一个间隔都阻塞，出错退出 1，证据不足退出 2。写入完成无法代表服务器已收到。不得以此替换旧发生器的历史基线。

## 断开集中服务后的本地明细

后台发送适配器可将一批事件交给独立进程中的 journal.append，事务提交后才确认。也可执行以下命令。使用各项目自己的本机数据库，切勿把数据库加入源码。发送器未连接本地适配器时，进程内未提交的明细会随进程退出而丢失。

    python3 -B scripts/performance/journal.py events.sqlite app search v1 --batch batch.json
    python3 -B scripts/performance/journal.py events.sqlite app search v1 --trace TRACE

每批 1 至 16 条，单条编码后最多 2048 字节，整个明细表保留 4096 条。来源、场景、版本、操作和跨度相同的重复记录只写一次。相同身份不同内容会阻止整个批次提交。磁盘不足、写锁和校验失败时保留已提交记录，调用方将本批视为尚未确认。不要在渲染线程调用同步写盘。接收器只能看到已投递抽样，完整计分需另外保存原始事件。

压力测试同时记录 CPU 时间、实际 RSS、读写量、网络字节和业务耗时。桌面工具可测本进程资源，浏览器的 JS 堆与资源大小只覆盖浏览器开放的部分。移动端 CPU、进程内存、能耗、闪存写入和桥接开销需平台工具。目标未登记或无法实测应标记缺项。过载先保留基础计数、首个与最坏异常，减少重复明细，停止新上报，最后按连续平稳次数分级恢复。宿主负责解绑计时、取消等待与释放资源。

## 实际入口与持久化复核

- 独立回环发生器分别报告 emissionStatus、entryStatus 和总 status。计划时刻固定，允许恰好一个间隔，不允许负数、无穷、重复序号或丢弃慢样本。连接不足计入失败。服务开始前的时间拆为从预定到 ASGI 和 ASGI 到业务入口。数据库取连接、执行与分批物化分开记录。不能把回环时钟算法复制到不同机器。主机并行负载与运行队列需单独留证。
- Python 对单列 ID 结果每批最多读取 96 行并检查完整顺序，保留全部值，避免整表临时 Row 同时驻留。不能将这个读取器套在多列查询、通用 ORM 或分页接口上。仅受信任的本机 ASGI 宿主可在 scope 的 extensions 中提供 koi.ingress.enqueuedNs，单位为本机单调纳秒。缺失时 queueUnavailable 计数增加，不从 HTTP 请求头推断排队时间。
- Python 正常应用生命周期独立保存最近 4 份快照，默认 .koi-runtime/performance.sqlite3，也可指定 APP_PERFORMANCE_HISTORY。用 app.core.perf_history.recent 只读回查。诊断进程中关闭 lifespan 的基准不覆盖落盘开销。
- Vue 路由宿主用 IndexedDB 的 koi.performance.v1 数据库。uni-app 通过平台异步存储按平台隔离。可使用 browserHistory.read() 或 appServices.history.previous() 读取最后提交的数据。两端在约 2 秒后合并保存，隐藏时尝试刷新。内存压力、超额或平台没有接口时保留已提交数据，在本机检查失败计数。
- Flutter 最小应用、管理端和工作台由宿主装配 PerfHistory，AppPerformance.history.previous() 读取最后成功提交的快照。原生使用应用支持目录，Web 使用 IndexedDB。旧工程升级时检查宿主挂接、暂停刷新、销毁解绑以及 path_provider 和 web 的版本，单独复制 koi_core 不会自动接入存储。低频记录与暂停刷新均有未落盘窗口，突然终止不可保证最后一条。平台未接入或缺少持久化时须显式留缺。桌面工具的 journal、archive 保留独立的批量去重、按场景检索与版本比较功能。
- 自动保存的快照只供诊断，不用于代替完整计分、跨设备基准或签发验收。真实设备开销、能耗、桥接量和生产数据库均需独立证据。

## 已有 npm 工程的锁文件冲突

当新旧来源中的 npm 锁文件变化时，升级预览会把同目录中待更换的锁文件及变更清单列入冲突。升级器不会自动覆盖锁文件。先在隔离副本保存这两个文件的原始版本和本地定制，再成对审查和合并，用项目指定的 Node、npm 完成干净安装与验证，随后重新预览。本地定制与来源不一致时保持冲突，逐项人工迁移，不强制覆盖。回退普通补丁后，人工合并的依赖也须成对恢复。禁止用修改过的工程重建原始来源。

同题相同重复编号的关键评分也会配对检查。若总体相同但单轮出现反向差异，`reviewByRepeat` 列出需要独立复核的轮次并返回 BLOCKED（退出 2）。严重误判、逐题或总体确认退化仍返回 FAIL（退出 1）。重新评估须保留所有原始答卷与评分，禁止只提交表现较好的一轮。

## 计分复核与故障恢复

- 采集方为每轮分配新事件标识并保留原始时间。跨版本复用整轮逐次事件，包括只换批次名或版本号，会阻塞比较。匹配依据为事件标识、起止时间、结果和正确性。任意改写标识或测时的真实性仍须通过独立采集记录核验。
- 固定到达率压测在两秒内读取并解析响应。responseMs 结束于完整响应，elapsedMs 包含收尾。逐次完成必须落在原分段内。缺少 responseMs 的历史数据采用整个接收时长保守判定。同一计时序列不得跨分段、跨批次计分。保持原计划与实际业务入口，额外诊断单列。
- 执行器在领取工作前检查取消。同步后台工作另核对包含排队的绝对截止时间。领取后取消只停止调用方等待，不能保证事务回滚。关闭先停止接纳，即使此时仍在启动也不得重新开放。
- 退出前刷新包含全部基础统计，不要求每次命中明细采样。Flutter 工作台用 drain 等待退出时请求的版本。平台强制终止进程可能中断落盘，应报告最后成功保存的版本。Flutter 上报退避由独立定时器驱动，断开时待发项计入 dropped，在途未确认项计入 unconfirmed。
- 已更新文件的旧版备份也是续装前置条件。备份缺失或校验失败时停止，恢复可信备份后再继续或回退。新建工程不继承之前的运行数据库、升级日志或来源封签。

## 交接与回归对照

- Python 同步连接由一个线程独占。异步上下文负责启动和排空，已接纳工作按顺序处理，关闭标记在队尾。通过同一事件循环统一计入在途和排队容量。操作异常只结束当前任务，已领取的同步操作无法被强制取消。必须按异步上下文协议关闭工作线程。
- 使用相同发生器和到达率正反序交替测试。分别记录突发和持续阶段的中位数、尾延迟、失败和超窗。先观察发出时刻，再对照入口前的剩余时间及前序工作的交叠。只使用单调时钟，额外采样按独立诊断批次报告。超窗不能从分母扣除，单批通过不代表跨批回归达标。
- uni-app 的视图计数和字节估算在同一次变更通知前完成。超过长度限制时保留更新次数和未测次数。弱网恢复时联查接口失败、重试、有效界面更新及历史回读，保留 H5 和微信真机的证据边界。

## Flutter 默认接入复核

最小应用、工作台和管理端在绑定初始化后安装 `AppPerformance`。入口用 `PerformanceRoot` 包住业务子树。不要在每个页面重新安装或销毁进程级记录器。切换应用根、内存压力、暂停和正常退出需单独测试。可等待退出的工作台在成功保存业务数据后尝试本地排空，最多等待两秒。诊断故障不改变业务的退出决定。强制终止仍可能丢失最后的未提交记录。

SDK 的帧统计按引擎构建时间计分，未识别刷新率、缺帧、窗口被取消和未完成排空必须阻塞。常规事件保留标量，只有采样、异常上下文和导出时才创建完整明细。每次正常自动提交后至少间隔两秒，按上份快照长度额外限制自动写入频率，持续目标约每秒 4 KiB。首份、手动、暂停及退出刷新单独计量。超过 128 KiB 时优先保留计数和异常分组，缩减最早的明细并标记 trimmedDetails。提交失败不会把旧快照改成成功的新记录。集中投递需要显式接收端，在途状态未知用 unconfirmed 记录。

在相同平台、构建模式、输入与操作节奏下，交替构建默认启用版和带 `--dart-define=KOI_PERFORMANCE_ENABLED=false` 的对照版。对照版关闭监测器、帧回调和本地快照，其业务调用仍须执行。特别核对启动、正常滚动、连续异常、降载、长时间闲置和恢复时的 CPU、常驻内存、写入量与唤醒次数。保留所有轮次、缺测与失败。纯 Dart 微基准只定位采集开销，不替代真实设备 Profile 和用户操作验收。

## Flutter 存量工程升级

使用相同工程名、模板、平台与配置生成旧版和新版，并在隔离副本中预览。来源元数据与历史内容摘要必须完整。工作区或嵌套锁发生变化时，受影响的成员 pubspec 与锁一并进入冲突清单。先保留原文件，在副本中手工核对与解析，然后重新预览。未被升级器写入的人工合并项需要自行保留回退副本。中断后继续或回退会再次核对依赖和文件权限，发现额外修改则停止。历史证据、机器路径和 Flutter 临时文件不作为可自动替换的新代码。不能用当前业务源码补造旧工程基线。

## Flutter 同版本开关增量

在相同源码、依赖、构建模式和设备上分别构建默认版及带 `--dart-define=KOI_PERFORMANCE_ENABLED=false` 的关闭版。原生编码与写入放在后台，Web 优先使用 Worker。所有引擎共享 1 秒 128 KiB、60 秒 240 KiB 的滚动写入上限。空闲排空后无需轮询。默认不开启上报。

按 `test_paired.py` 的字段构造独立试验登记与原始窗口，每组至少三对同版本预试，然后按关开、开关、关开、开关收集四对窗口。每个场景单独计算，Z4 仅代表该机条件。计量源须提供完整进程 CPU 毫秒列表、同时点合并 RSS 字节序列、诊断写入的毫秒时间与字节、独立应计帧序列、逐帧 UI 和光栅微秒、放电状态整机剩余能量 nWh。启动每组五次，滚动每组预热后往返 30 次，持续工作至少 5 分钟，后台空闲至少 30 分钟。设备能力不足时保留缺测。

`python3 -B scripts/performance/paired.py plan.json samples.json --approved <事前登记的规则摘要>` 输出独立的开销结论。误差取预试最大差异与仪器误差较大者，跨线复测仍不明确则阻塞。严格执行体验、已批准历史版本回归和升级前对照。样例数据只能自测，判定器无法独立核验物理来源或审批人。上报未知、历史缺测、冲突和额外重试须分开报告。

## 存量迁移的两份对照

运行 `python3 -B scripts/performance/upgrade_gate.py current.json current.proof.json registry.json approved-history.json before.events.json --approved <升级前事件摘要>`。历史批准记录和升级前实测分别复算。升级前摘要由独立保管的原始事件按 `gate.digest` 计算。启动和同步场景保留原规则并追加每轮中位数退化不超过 10% 的约束。若一项失败、另一项缺证，整体仍为失败并附缺证清单。

跨阶段跟踪使用 `PerfTrace.run`，重复尝试传入相同的操作标识和不同的尝试序号。未提供可靠标识时分开记录。运行时仅向已有执行路径附加计时，业务结果由宿主只读接口提供。`reconcilePerformance` 保留账本状态和实际采集阶段两类证据，缺测不补零。
