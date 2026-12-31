---
name: agent-efficiency-retro
description: 复盘 Claude Code、Codex、dsh 或 Antigravity 会话「为什么这么慢 / 为什么调用了这么多次工具」。当用户问某个项目的 agent 执行效率、耗时、工具调用次数是否合理，或要求统计浪费在哪时使用。从会话记录统计工具调用、一轮多调用比例、单轮耗时随上下文的变化、重复读取、等人时间和报错浪费；也统计审核方发出的验收判定：首次验收通过率、平均返工轮数、返工原因分布。
---

# Agent 效率复盘

**一句话**：总耗时 ≈ **轮数 × 单轮耗时**。复盘就是分别量这两个乘数，再按原因归类。不要凭印象下结论，结论要来自统计数字。

执行方规则装在 `~/.claude/AGENT-EFFICIENCY.md`，由全局 CLAUDE.md 引入。

## 用法

```bash
python3 ~/.claude/skills/agent-efficiency-retro/retro.py \
  --project='-data-projects-sub2api*' --since=2026-10-05T09:14:00Z [--until=...]
```

- `--project` 要用 `=` 的写法。目录名以 `-` 开头，空格分隔会被当成另一个选项。
- 目录名是项目路径把 `/` 和 `.` 换成 `-`；worktree 会多出 `--claude-worktrees-<名>`。先 `ls ~/.claude/projects | grep <项目>` 确认。
- Codex 会话用 `--agent codex`，`--project` 填项目的绝对路径，不用换成目录名：

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent codex --project /path/to/project --since=2026-12-27T00:00:00Z
  ```

  子目录里开的会话也算；Codex 自己的审批会话（guardian）不算。你自己是 Codex 会话、用户又没说是哪种时，用这一条。
- dsh 会话同样写，换成 `--agent dsh`。它的记录是压缩的，由 `node` 解压；分叉出来的会话只算分叉之后的部分。你自己是 dsh 会话、用户又没说是哪种时，用这一条。
- Antigravity（`agy`）会话换成 `--agent antigravity`。你自己是 Antigravity 会话、用户又没说是哪种时，用这一条。
- `--since` 用派活的时间：Event 的 `created_at` 是 Unix 秒，可以直接传。

## 单任务段成本统计（独立 CLI）

需要按任务段观察已报告 token usage 时，使用 kit 的独立 `tools/ticket-cost.py`，不要给 `retro.py` 增加参数或把它的七节结果当成本明细。从 kit 仓库根目录运行，并显式选择审核方/执行项目、每个 transcript 文件和 UTC `[since, until)` 时间窗：

```bash
python3 tools/ticket-cost.py \
  --project reviewer=/path/to/reviewer-project \
  --project executor=/path/to/executor-project \
  --transcript reviewer=/path/to/selected-reviewer.jsonl \
  --transcript executor=/path/to/selected-executor.jsonl \
  --since 2026-10-25T00:00:00Z --until 2026-11-01T00:00:00Z \
  --json-out ./ticket-cost.json
```

它只扫描明确列出的本地文件；不会自动发现会话目录，也不访问 daemon、模型或认证配置。同一标签可重复指定多个文件，且每个 transcript 标签必须在 `--project` 中声明。报告只反映所选 transcript 中已报告 usage，不是完整账单；按 `(项目标签, assistant message.id)` 去重，冲突只影响冲突字段，缺失值不补零。公式为 `total_input = input_tokens + cache_creation_input_tokens + cache_read_input_tokens`，`uncached_input = input_tokens + cache_creation_input_tokens`；API integrity 独立报告，不过滤 usage。Event 的 tool-use/result 按 `(项目标签, tool_use.id)` 跨所选文件配对。任务切分和审核方分摊是启发式/时间窗估计，活动秒数是相邻调用间隔不超过 300 秒的代理量；未关联或存在歧义的终止 Event 不结单，并在 `totals.business.unmatched_terminal_count` 中计数；重叠、截尾、unknown 和无可比基线必须按质量字段一起解读。周/项目业务时间汇总保留无调用的完整段，按模型分组仅计 usage；可选 JSON 导出拒绝覆盖既有文件；`0` 为完整或无样本，`1` 为 partial，`2` 为输入/资源错误。默认输入和规模上限见 kit `tools/README.md` 的“Offline task-cost report”。

## 七项输出怎么读

| 节 | 看什么 | 参考线 / 判断 |
|---|---|---|
| 1 工具调用 | 主会话和子代理的总数 | 约 300 行生产代码 + 600 行测试的功能，连同红绿、变异和提交，**一百次左右**就够了 |
| 2 一轮多调用比例 | 一次回复里发起多个调用的占比（**含子代理**，只看主会话会更低） | 越高越好；2026-10-05 sub2api 主会话只有 5% |
| 3 单轮耗时 vs 上下文 | 只取缓存命中 >90%、输出 <200 token 的轮，排除命中率和写长代码的干扰 | 300k 以内约 7–9s，300–400k 约 13s，500k 以上约 21s。**缓存只省钱，不省这部分时间** |
| 4 重复劳动 | 同一文件被读的次数、`git status` / `git diff` 的次数、子代理调度、代码图调用（不含 `drsg-events`，Event 调用单列一个数） | 同一文件读到两位数、`git status` 上百次，都说明有问题 |
| 5 等人 | 主会话中超过 2 分钟、且下一条是用户文字消息的空档 | 计入编排成本，例如需要人转告的 Event |
| 6 no such file | 报错次数和对应的命令 | 多数是工作目录不对：命令失败时 `cd` 不会保留 |
| 7 验收判定 | 审核方项目发出的 `验收通过：`/`验收通过并授权提交：`/`commit_auth_post` 与 `验收不通过：`；首次验收通过率、平均轮数、未结单数；`验收不通过：[类别] …` 方括号里的原因类别和它们所属的层；`设计<判定>，计划<判定>：` 形式的评审里设计层退回几次；`验收逃逸：` 开头的修复单有几条、涉及几张不同的原单，逃逸率 = 原单数 / 窗口内通过单数 | `--project` 要选**审核方**项目。B 级首次验收通过率接近 0、某类原因反复出现，就把它补进判据模板或执行方的自检清单（见 `CROSS-PROJECT-REVIEW.md`「原因类别」）。逃逸率看的是标注覆盖：零标注那一行表示没人标注，不代表没有逃逸；原单在不在窗口里只按它的 Event key 时间戳判断，只有 SHA 时标「时间未知」 |

## 统计陷阱

- **调用数按 `tool_use` 的 id 去重，回复数按 `message.id` 去重**：同一条消息在 transcript 里会写成好几行。不要 grep 字符串计数。
- Codex 的一次脚本调用里可以跑几个命令，这里按命令数算；脚本什么都没跑时算一次 `exec`。被读的文件取自命令（`cat`、`sed` 等），计入第 4 节。
- 单轮耗时量到这次回复的第一段内容写完为止。几种 agent 分段不同（dsh 量到整条回复写完；Antigravity 量到第一个工具开始，没有调用工具的回复不计），**耗时不要互相比**，只和自己比。
- 第 3 节是相关性，不是对照实验：上下文大的轮次集中在会话后段，可能正好赶上更难的步骤。回报时要写上这一条。
- 第 5 节的空档阈值是人为设的（2 分钟），只能当量级看。
- 第 7 节按收件项目分单：同一项目同时只做一单（串行规则），一次「通过」结束一单，之前的「不通过」都算这一单的轮次。并行派了几单、或判定没按格式写前缀，这一节就不准。工具调用返回报错的不计；没写方括号的不通过记为「未标类别」。判定从 `event_post`、`event_reply`、`commit_auth_post` 三种调用里取：`event_reply` 的输入里没有收件项目，从工具结果「posted … to <路径>」读出，结果里没有这一句的不计。「验收逃逸：」仍只认 `event_post`。
- 终端会截断长输出。脚本输出很长时，先重定向到文件再看。

## 复盘报告的骨架

1. 一句话结论：慢在轮数还是单轮，各贡献多少。
2. 时间线：派活、交付、判定各节点的时间，标出等人和串行空等的段落。
3. 原因按影响排序，每条附上数字。
4. 改进分成「已落地」和「待做」两类，每条写清作用对象（全局 CLAUDE.md / 项目设置 / 派活方式）。
5. 证据边界：哪些是统计出来的，哪些是推断。
