# 历史记录的读写流程

## 修改功能时从哪里看

| 要改的行为 | 代码入口 | 需要检查的结果 |
| --- | --- | --- |
| 开库、重试、归档 | `HistoryService.swift`、`StoreWorker.swift` | 首次打开可以用单独的工厂。只有失败状态保存重试工厂，重试时立即撤下旧诊断和归档入口。 |
| 轮询、休眠、重试次数 | `CaptureMonitor.swift` | 失败重试针对同一剪贴板版本，系统要求询问时只读一次。 |
| 读取、排队、写入和清理 | `CaptureCoordinator.swift`、`ClipboardAccess.swift` | 备份期间继续轮询，写入前复查排除规则，回填已消费的版本不重复保存。 |
| 历史、收藏、标签 | `Core/HistoryStore.swift` | 事务成功后更新内存列表。收藏内容或顺序改变时更新收藏版本，供快照判断是否需要携带收藏。 |
| 显示变化 | `HistoryService.swift` 的 `publish` | 先替换列表，再执行完成回调、通知观察者并更新 OCR 候选。快照省略收藏时保留原收藏。 |
| 状态栏菜单 | `StatusMenuController.swift`、`AppDelegate.swift` | 菜单项引用由控制器持有。`rebuild()` 是唯一创建菜单项的入口，`refreshDynamic()` 只重建连点器与屏幕常亮两个子菜单，`setPaused(_:)` 只改勾选。 |

## 新增面板操作

以编辑标签为例，`HistoryPreviewCoordinator.swift` 收集输入，调用 `HistoryService.setTags`。服务负责繁忙状态、错误报告和快照发布。`HistoryStore.setTags` 在事务中读取并验证原标签，返回实际保存的标签。界面直接使用返回值，无需再查询数据库。

需要读写正式库的动作交给 `StoreWorker` 串行执行。不要把可变的 `HistoryStore` 带回主线程。一次复制可能先保存外部剪贴板内容，再因回填失败而报错，因此 `runAction` 即使收到动作错误也会发布最新快照。

## 列表加载与检索

- `HistoryStore.load()` 一次查询读取列表所需的字段。`RecordCipher.swift` 在数据库队列中复制密文，按批并行解密。标签与名称分别保留读取错误，不能因这些字段损坏而归档有效正文。历史和收藏共享正文索引，名称只留在收藏副本上。
- `SearchRanker.swift` 按候选条数和文本量选择 1～4 路搜索，单条长文本只计入一份工作量。按原位置打破同分，保持键盘选取顺序。`EntryPresentation.swift` 中的名称索引随改名替换，旧快照可继续检索原名称。
- `EntryPresentation.swift` 的 32 MiB 索引预算是软上限：单条不超过 64 KiB 的搜索快照不记账，历史保留条数上限 500 时最多额外占用 500 × 64 KiB。预算耗尽后的条目只保留字符掩码，正文匹配退回分块扫描。
- `Core/HistoryStore+Favorites.swift` 在拖动区间内平移顺位，允许存在空位。区间内有并列顺位或数量不符时，使用完整列表重新编号，写入失败由同一事务回滚。

对比优化前后的数据可参考[性能基准说明](../Benchmarks/README.md)。其中的 `manyMid` 场景衡量收紧上述预算的代价：全部快照记账后，500 条大小混合的长文本检索慢约 41%，只省约 10 MiB。

## 收录时序

1. 跨设备剪贴板读取可能阻塞，读取在数据库队列外执行。读取完成时再判断备份是否仍在进行。
2. 常规收录等待写入结束再恢复轮询。备份期间由 `ClipboardAccess` 暂存内容，排队请求只保存版本号和剩余重试次数，轮询可以继续读取下一版。
3. 历史满额时，先保留可能被淘汰的末项。若它被移出历史，等新快照发布后再清理，让旧列表上已经提交的复制仍能拿到原文。
4. 退出时先停止轮询。读取、写入、清理分别登记到同一个 `DispatchGroup`，每一阶段在结束前登记下一阶段。退出超时后，迟到的读取结果不再入库。

后台回归用例见 `HistoryServiceTests.swift`、`BackupAndCopyTests.swift`、`ClipboardTests.swift` 和 `ImageOCRTests.swift`。涉及窗口焦点和系统权限的行为需另做前台验证。

## 测试分层

两套测试并非重复，改动时按改动对象选择即可：

- `Tests/ClipNestCoreTests`（SwiftPM，`macOS/test.sh` 中以 `swift test` 运行）只覆盖 `macOS/Sources/Core` 的纯逻辑与存储，包括检索排序、键位路由、数据库迁移、备份归档与连点器状态机。
- `macOS/Tests`（自建 harness，与应用编成同一模块）覆盖应用层集成，包括 AppKit 面板与窗口、剪贴板读写、Vision 识别、设置页与状态栏菜单。`CLIPNEST_TEST_MODE=headless` 只运行不需要窗口焦点的用例。
