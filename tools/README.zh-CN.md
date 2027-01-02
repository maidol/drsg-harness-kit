# Claude Code 长期记忆层

[English](README.md)

> 为 Claude Code 编写，Codex 也可以用（见「Codex 入口」）。hook 契约（`SessionStart` / `UserPromptSubmit` / `SessionEnd` 以及 transcript 路径）和 `claude mcp add` 注册流程都属于 Claude Code；要移植到其他 harness，需要替换 `templates/hooks/` 以及 `install.sh` 中的相关调用，底层记忆层无需改变。两个 MCP server（`codegraph-router.py`、`mcp_events.py`）已经与 harness 无关，任何 stdio MCP 客户端现在都可以注册它们。

只需一条命令，即可把 Dr Strange 变成 Claude Code 项目的持久化跨会话记忆层：图会记住之前的会话结论，每个新会话都会从摘要而不是空白上下文开始。

运行时包含七个 Python hook 模板、一个安装器和一个 daemon 控制脚本。`drsg_hook_common.py` 与 SessionStart、UserPromptSubmit、SessionEnd 和 detached L3 digest hook 一起部署；`tools/drsg_rpc.py` 是六个工具共用的回环 RPC 客户端。`memory-backup.py` 保留独立 transport。不需要插件、不需要注册服务，也不会有数据离开本机。

`tools/claude-model-picker.sh` 是一个 Bash 函数，会在交互式 `claude` 启动前询问模型。未设置 `CLAUDE_PICK_MODELS` 时，它通过 `tools/claude-model-discovery.py` 查询配置的网关，失败时退回静态选单。程序文件随 tools 部署，但全新安装默认不启用。可在安装时用 `setup.sh --model-picker` 显式启用，也可之后运行 `~/.drsg-memory/tools/claude-model-picker-config.sh enable`；传 `disable` 可关闭。普通安装/更新会保留当前选择。详细说明见仓库根目录 README 的「启动前选模型」一节。

同一个函数还可以在用 `.drsg/lanes` 启用的项目里显示 Event 车道菜单，由 `tools/claude-lane-picker.py` 提供。前提是已启用模型选择器；只想要车道菜单就设 `CLAUDE_PICK_MODEL=0`。详见根目录 README 的同一节。

`lane-statusline-config.sh enable|disable`（或 `setup.sh --lane-statusline`）让状态栏显示声明的 Event 车道，默认关闭；标签由 `lane-label.py` 打印。详见根目录 README 的“状态栏显示车道”一节。

## Codex 入口

由 `setup.sh --project DIR --codex` 安装，用法见根目录 README 的「Codex」一节。

`codex-hook.py` 是 Codex 唯一运行的钩子命令；`codex-mcp.py` 启动 Event 服务，画带 Event 车道的状态栏（单独一个服务，只在 `--lane-statusline` 时启用），并为记忆服务提供请求头；
`codex_project.py` 读取使用 Codex 的项目名单。两个入口都会设置 `DRSG_HARNESS=codex`。

开始或恢复会话时，`codex_graph.py` 为项目运行 `codegraph.sh hook`：代码图 daemon 没运行就拉起，并在终端提示，和 Claude Code 一样。
超过 8 秒会话先继续，启动在后台接着做。不检查 `CLAUDE.md` 和 Claude Code 的设置。

用 `--no-daemon` 启动、且不是 `exec` 或 `review` 的 Codex 进程才能接 Event（`event.py` 的 `codex_owner`，`drsg_hook_common.py` 里有同样一份），其他会话只读。
租约文件、车道和 owner 检查与 Claude Code 会话是同一套。`event-poller.py` 会脱离 Codex 的钩子，用 `codex queue` 唤醒会话，通过 `codex app-server` 给以那条消息开头的会话起名，并继续运行；
那条消息到达时，由 `event-wake-relay.py` 附上 Event 正文，或者把它拦下。

`codex_transcript.py` 把 Codex 的会话记录换算成 Claude Code 会话记录的行，统计和引用工具调用的代码都读换算后的行（会话结束钩子、L3、请求协助提醒、`agent-efficiency-retro`）；
Codex 改了记录格式时，改这一个文件。`dsh_transcript.py` 对 dsh 会话的事件做同样的换算，供停下前的提醒、会话结束钩子和 `agent-efficiency-retro` 使用。`codex_handoff.py` 在 `PostCompact` 时运行，用这些行整理交接，交给 `compact_handoff.py` 保存。

`codex-shell.sh` 定义 shell 函数 `codex`，由 `codex_config.py` 在 `~/.bashrc` 里加一行引入。它运行 `codex_launch.py`：
算出参数和车道，然后自己变成 Codex（`exec`）；出错时按你输入的原样运行。里面列着 Codex 带值的选项和子命令，Codex 新增时要一起更新。

`codex-commit-guard.py` 把 `git -C 目录 commit`、`git -C 目录 push` 改写成 Codex 审批规则看得到的 `cd 目录 && git …`，其余看不到的提交、推送和 PR 写法一律拒绝。

`codex_config.py` 在 `CODEX_HOME`（默认 `~/.codex`）下写入和撤销 kit 的条目，其他内容不动。
`codex_config.py statusline on|off` 开关状态栏；`refresh` 不改变这个选择。

`codex-endpoint.py` 让 Codex 连接用户自己的端点。它用 `codex_config.py` 的函数改 `config.toml`，用 `codex debug models --bundled`
的输出生成模型清单，所以 Codex 升级后要重新生成。`PATTERN` 是不认识的模型套用哪个模型的设置。

```bash
python3 ~/.drsg-memory/tools/codex-endpoint.py set https://gateway.example/v1 --model NAME
python3 ~/.drsg-memory/tools/codex-endpoint.py set http://gateway.example:3458/v1 --plain-http
```

`codex_rules.py` 把 `claude/*.md` 里的公共规则改写成 Codex 的写法，`setup.sh` 会把这些源文件复制到工具目录旁边。
只改 `claude/*.md`：替换表里的某句原文变了，`tests/codex-config.sh`、`tests/codex-agents.sh` 或 `tests/dsh.sh` 会变红，这时把表一起改掉。
dsh 和 Antigravity 用的是 Codex 的写法，再按 `DSH`、`AGY` 两张表各改几处。

`dsh_config.py` 对 dsh（deepseek-harness）做的事和 `codex_config.py` 对 Codex 一样，写在 `~/.dsh/cordis.patch.yml` 的一个标记小节里。
dsh 没有钩子命令，只有运行在它自己进程里的插件：`dsh-plugin.mjs` 把每个事件交给 `dsh-hook.py`，后者运行同一套钩子脚本和守卫，
输出要加入会话的文字、拒绝原因或要问的问题。`hook_run.py` 是 `codex-hook.py` 和 `dsh-hook.py` 共用的部分。插件只按会话的权限模式决定这个问题是弹窗、拒绝还是不问，出错记在 `~/.drsg-memory/logs/dsh.log`：

```bash
python3 ~/.drsg-memory/tools/dsh_config.py check
```

`dsh web` 的会话都可以接 Event；`dsh headless`、子 agent 和在 dsh 里运行的命令不行。一个 dsh 进程里有很多会话，所以 `dsh-hook.py`
用 `DRSG_AGENT_SESSION=<pid>:<会话 id>` 把进程和会话一起告诉它运行的脚本（`event.py` 的 `named_session`），租约、车道和 owner 检查与 Claude Code 会话是同一套。
车道按会话记：启动 `dsh web` 时给了 `DRSG_EVENT_LANES` 就用它，否则读 `~/.drsg-memory/dsh-lanes/<会话 id>`，都没有就是默认车道。
项目里有 `.drsg/lanes` 时，插件在新会话里问用户，输入 `/lane` 时再问一次；问题由 `dsh-lanes.py` 按 `claude-lane-picker.py` 的车道清单写出，回答也由它检查。
用户回答之前，或者菜单出错时，这个会话不负责任何车道。
标题旁的车道标签是 `dsh-lane-label/`，单独算一个插件，因为 dsh 靠 `package.json` 找网页代码：`client.js` 每 3 秒向 `dsh-plugin.mjs` 的 `/drsg-kit/lane` 问一次，文字由 `dsh-lanes.py` 写。
目录和车道都相同的会话里，插件只为最早打开的那个运行 `event-poller.py`；它以退出码 2 结束时，插件等会话空闲再发一条固定的消息。
消息到达时由 `event-wake-relay.py` 附上 Event 正文，没有要处理的就由插件丢掉。会话归档或关闭时交还租约，由下一个会话接手。

插件还给这些会话七个工具：`event_list`、`event_post`、`event_reply`、`event_fetch`、`event_done`、`event_take`、`commit_auth_apply`，名字和 Claude Code 里一样
（`mcp__drsg-events__…`）。说明取自 `mcp_events.py`，每次调用运行一次这个脚本。没有把它登记成 dsh 的 MCP server，因为 dsh 只会为所有会话启动一个，也不告诉它是哪个会话在调用。
`event_done` 和 `commit_auth_apply` 只有负责该 Event 车道的会话能用；点“停止”不会打断 `commit_auth_apply`。
会话被 Event 唤醒之后、用户说话之前，自动审查模式下用命令提交、推送或开 PR 也要弹窗：dsh 的审查可能把 Event 里的话当成用户的要求。
这七个工具本身在自动审查模式下不经过审查，和 Codex 里一样：审查只认用户亲口说的话，否则每次回复 Event 都要等人点一下。工具自己的检查都还在：
只有负责车道的会话能关单和提交，`commit_auth_apply` 照样核对审核方、分支、父提交、文件和 tree。这个模式下，dsh 实验性的 `hooks-claude-code`、`hooks-codex` 包里的钩子也看不到这几次调用。

`agy_config.py` 对 Antigravity（`agy`）做同样的事，写在 `~/.gemini/config` 的两个 JSON 文件里，里面用户自己的内容不动。
`agy` 每个事件运行一条命令 `agy-hook.py`，由它运行同样的钩子脚本，再按 `agy` 要的格式回答。`agy` 没有提问、恢复会话、
压缩这几种事件，所以 `agy-hook.py` 在每次调用模型之前读会话记录里新增的几行，读到哪里记在
`~/.drsg-memory/antigravity/<会话 id>.json`。`agy-mcp.py memory` 把标准输入里的 MCP 消息转给记忆服务并带上令牌；
`agy` 自己只能从配置文件里取令牌。`agy-mcp.py events` 是 Event 工具的服务：`agy` 为一个窗口只起一个，每次调用时说明是哪个会话。

`agy_session.py` 判断一次钩子或调用属于哪个会话、能不能负责 Event（窗口带 `--no-server`），和 dsh 一样用
`DRSG_AGENT_SESSION` 传下去。用户说第一句话时（`AGY_WAIT=1` 时一打开就）由钩子启动 `event-poller.py`，它像在 Codex 里那样脱离会话。要唤醒会话时，它删掉项目里的
`.drsg/agy-wait.<会话 id>.<pid>`：模型按提示运行 `drsg-events-wait`，钩子把它换成一个等这个文件消失的循环；后台命令一结束，
`agy` 就开始新一轮。轮询器在沙箱外运行，`agy` 可能把命令放进沙箱，里面看不到记忆服务和别的进程。Event 正文由
`event-wake-relay.py` 在下一次调用模型之前送到。`agy_session.py` 单独运行时输出状态行里的文件夹名和车道，带 `context` 参数时加上已用的上下文，带 `quota` 参数时加上 5 小时额度和周额度的剩余。

`agy-shell.sh` 由 `~/.bashrc` 加载，定义 shell 函数 `agy`；`agy_launch.py` 决定一次启动补哪些参数，车道菜单用 `codex_launch.py` 的。
它还把项目 `.drsg/agy-compact` 里的数放进 `AGY_CLI_AUTO_COMPACT_OVERRIDE`，`agy` 只从这个变量读压缩上限。单独用一个文件，是因为 setup 每次都重写 `.drsg/env`。

`agy_transcript.py` 把 agy 的会话记录换算成 Claude Code 的格式，和 `codex_transcript.py` 对 Codex 做的一样；两者的压缩交接都由
`codex_handoff.py` 整理。agy 没有压缩事件，`agy-hook.py` 在记录里看到压缩后，赶在下一次调用模型之前运行它。

agy 没有会话结束事件，`agy_records.py` 把已关掉的窗口里各会话的记录交给 `session_end.py`。窗口关掉时由轮询器运行，每个会话开始时也替其他会话运行一次。压缩后没再调用模型就关掉的会话，交接也由它补写。

检查配置是不是最新：

```bash
python3 ~/.drsg-memory/tools/agy_config.py check
```

仅供测试：`AGY_USERNS_FILE` 指定一个文件，代替它要读的那项系统设置（系统让不让 `agy` 建沙箱）。

要再支持一种 agent：在 `setup.sh` 的 `AGENT_TABLE` 里加一行，再写一个像 `codex_config.py` 那样的脚本，
支持带目录的 `on`、`off`、`uses` 和不带目录的 `refresh`。

`codex_agents.py` 写项目的 `AGENTS.md`：和 `CLAUDE.md` 同样的几段，都来自 `tools/templates/` 里的模板。
`codegraph.sh rules` 和 `install.sh` 的退出开关也会更新它。`CLAUDE.md` 引用了 `AGENTS.md` 时不写文件：
`codex-hook.py` 在 `SessionStart` 运行同一个脚本，由它把这几段输出给会话。

它还会从 `CLAUDE_SKILLS_DIR`（默认 `~/.claude/skills`）链接 kit 的 skills。
下面这条命令列出缺失的配置，包括还没信任的钩子：

```bash
python3 ~/.drsg-memory/tools/codex_config.py check
```

信任之后内容又变过的钩子，Codex 也会跳过，而这只有 Codex 自己知道。所以 `check`、审计和 `setup.sh`
会通过 `codex app-server` 问它，不调用模型，约一秒。10 秒内没有回答，或者它答不了时，`check` 打印一条
note，只按信任记录判断。

## 代码图路由器与 usage report

运行时 bundle 包含 router 和 usage-report 二进制，但项目配置默认是可选的。使用 `codegraph-router-setup.sh` 配置 router MCP 访问，使用 `codegraph-usage-setup.sh` 配置 Stop hook 报告，或者使用显式的组合封装脚本 `codegraph-hub-setup.sh`。usage report 同时统计本地原生代码图调用和经由 router 的 `codegraph` 调用；它不会由 `install.sh` 或默认的 `setup.sh` 安装。

主工作区/当前分支规则由 `setup.sh` 默认安装，且独立于 `--no-skills`。可用 `~/.drsg-memory/tools/main-branch-workflow-config.sh enable|disable|status` 管理用户级导入和持久关闭状态；`setup.sh --no-main-branch-workflow` 也可关闭。标记文件位于 `$CLAUDE_CONFIG_DIR/.main-branch-workflow.disabled`（通常是 `~/.claude/.main-branch-workflow.disabled`）。这是指导规则，不是强制执行的沙箱，也不会切换分支。

## 离线任务段成本统计

`ticket-cost.py` 是独立的只读 CLI，不会改变 `retro.py` 的七节报告。从 kit 仓库根目录运行时先进入 `tools/`；下面的示例命令相对本文件所在目录。运行时显式指定项目身份、transcript 文件及左闭右开的 UTC 时间窗。同一项目标签可重复指定多个 transcript。`--json-out` 可选；目标文件已存在时拒绝覆盖。

```bash
cd tools
python3 ticket-cost.py \
  --project reviewer=/path/to/reviewer-project \
  --project executor=/path/to/executor-project \
  --transcript reviewer=/path/to/selected-reviewer.jsonl \
  --transcript executor=/path/to/selected-executor.jsonl \
  --since 2026-10-25T00:00:00Z --until 2026-11-01T00:00:00Z \
  --json-out ./ticket-cost.json
```

JSON 包含逐段明细、三个未归属桶、所选观察窗总量，以及按 UTC 周一、项目和实际调用模型分组的汇总。Token 是 transcript 中已报告的 usage，不是账单；缺失或冲突字段保持 unknown，不补零。墙钟秒数包含等待；活跃秒数是相邻调用间隔不超过 300 秒的代理量，不是 CPU 时间或人员工时。审核方 usage 按时间窗估计分配到在途段；重叠和任务外 usage 保留在桶中。任务段是基于 Event 关联的启发式观察，不是精确还原的工单；未关联或存在歧义的终止 Event 计入 `totals.business.unmatched_terminal_count`，且不会结单。`no_comparable_baseline` 不代表模型优劣结论。

工具只读取明确列出的文件，不查询 daemon、模型服务、真实 Event API 或认证配置。输出不含 transcript 正文、Event key、message/session ID 或本地文件路径。退出码：`0` 表示完整结果或无样本，`1` 表示 partial 报告，`2` 表示输入错误或超过硬资源限制；fatal 错误不写 JSON。默认限制：单行 4 MiB；最多 200 个文件、总计 1 GiB；16 个 executor；100,000 个调用；Event 与任务段各 20,000；并发 128；模型 500；segment-model 检查 1,000,000；输出行 100,000。

Usage 行按 `(项目标签, assistant message.id)` 去重。副本中相同的已报告值只计一次；同一字段出现不同的已报告值时，仅该字段变为 unknown；缺失或非法副本不会抹掉唯一合法值。派生公式为 `total_input = input_tokens + cache_creation_input_tokens + cache_read_input_tokens`、`uncached_input = input_tokens + cache_creation_input_tokens`，各项必须全部已知。API integrity 独立报告，不会过滤 usage。Event 的 `tool_use` / `tool_result` 按 `(项目标签, tool_use.id)` 在全部显式选择的文件间配对，不受文件顺序影响；只有唯一关联到一个任务段的终止调用才会被归属一次。transcript 标签也必须在 `--project` 中声明。

业务汇总包含每个完整任务段，即使它没有可归属调用也不会消失。周和项目级时间统计每段只计一次，不会按模型重复；按模型分组只汇总 usage，因此其 wall-clock 字段明确标记为 unknown/未按模型归属。时间戳归属未知会向段-模型和模型组的值及样本数传播，同时保留业务、integrity 与已知值的独立统计。终端摘要显示业务、时间、各维度/usage 的分母，并明确报告无可比基线。

模型安全显示保留普通路由字符（含 `+` 和 `[1m]`）；其它合法名字统一显示为确定的 `~model-<SHA256>` 标签，段明细与分组一致，不合并丢量、不回显原始不安全文本。周/项目时间指标提供 `sample_count`、`mean`、`median`，只按该指标已知的任务段独立计算。

## 架构

```
任意 Claude Code 项目                  一个共享 daemon（~/.drsg-memory/）
┌────────────────────────────┐        ┌──────────────────────────────┐
│ .claude/hooks/（4 个脚本）  │──RPC──▶│ 一个 `drsg serve`             │
│   session_start / end      │        │   持有 memory.drsg             │
│   user_prompt / l3_digest  │        │   每个仓库一个 Project 节点    │
│ .drsg/env（指向它）         │        │   地址 127.0.0.1:7700          │
│ settings.local.json hooks  │        └──────────────────────────────┘
│ MCP: drsg @ /mcp           │──HTTP──▶（多个 agent，一个数据库）
└────────────────────────────┘
```

- **共享，而不是每个项目各自拥有。** 一个 daemon 管理所有项目的记忆。原生后端允许每个数据库只有一个进程，因此 daemon 是多个 agent（或多个编辑器）并发读写同一张图的唯一方式。
- **分离，而不是混在一起。** 每个项目都是一个 `Project` 节点；Facts 通过 `ABOUT` 边挂在项目下。Recall 按项目的 `path` 过滤。
- **三种写入途径。** L1：hook 从 transcript 中提取的结构化事实——涉及的文件、执行的命令和工具结果。L2：模型按照会话开始时注入的协议自行写入的结论；价值主要在这里，但它只是 prompt，没有任何机制强制或验证。L3：对 transcript 尾部进行 LLM 提炼（可选，默认关闭）。
- **两种读取途径。** SessionStart 为当前项目注入压缩后的摘要；UserPromptSubmit 根据刚刚输入的内容，从**所有**项目中召回 Facts，并标明来源。
- **摘要最长 2000 字符。** 每条 Fact 约占 21 字符；超出时保留最新的 Fact，末尾一行写明还有几条没列出，例如 `（另有 37 条较早的 Fact 未列出）`。要换个上限（`0` 表示不限），写进项目的 `.drsg/env`，下次会话启动时摘要会重建：

  ```bash
  echo 'DRSG_BRIEFING_MAX_CHARS=3000' >> .drsg/env
  ```
- **压缩后保留必需上下文，但不重复低价值内容。** SessionStart 仍会在 `compact` 时运行，并给现有 Session 节点加戳。压缩后会保留纠正上下文 `COMPACT_CONTEXT`、未关闭的 Event 和写记忆协议，但省略 `Briefing:` 与 `Recent sessions:`。startup、resume 和 clear 仍保留现有摘要及 recent-session 行为。

## 前置条件

- `drsg` 二进制。`serve.sh` 会启动它；通过 `--bin` 或设置 `$DRSG_MEM_BIN` 指定。
- **`drsg serve` 的 `/mcp` endpoint**，用于 MCP 注册步骤。hook 本身只需要 `/rpc`，没有 `/mcp` 也能工作。
- Python 3、`curl` 和 `openssl`（用于生成 token）。

## 安装

```bash
# 在此目录执行
./install.sh /path/to/project --bin /path/to/drsg
```

**之后重启 Claude Code 会话**——hook 和 MCP server 在启动时读取。

除非指定 chat provider，否则 L3 提炼处于关闭状态：

```bash
./install.sh /path/to/project --bin /path/to/drsg \
  --l3-chat openai            # 或 deepseek / qwen / ollama
```

`--l3-chat` 也接受原始的、兼容 OpenAI 的 base URL——例如自托管 proxy——但只有接受该参数的 daemon 的 `digest.run` 才能使用；使用上面的 preset 名称时，任何 daemon 都可以。provider 契约由 memory daemon 实现，而不是由本仓库实现。

### 默认工作流权限

`workflow_permissions.py` 分两层管理权限。普通 `setup.sh`（包括 `--no-skills`）向用户级 `settings.json` 合并 `Edit(//tmp/**)` 和带标记的 `autoMode.allow` 文案；目录取 `CLAUDE_CONFIG_DIR`，默认 `~/.claude`。项目安装向 `.claude/settings.local.json` 合并精确的 allow：八个 `mcp__drsg-events__` 工具（`event_list`、`event_post`、`event_reply`、`event_fetch`、`event_done`、`event_take`、`commit_auth_post`、`commit_auth_apply`），以及 20 个只读的代码图工具，auto mode 调用它们时不再经过分类器：十四个 `mcp__drsg-watch__` 工具（`affected`、`attachments`、`context`、`describe`、`describe_plane`、`fathom`、`get_node`、`history`、`impact`、`list_planes`、`mounts`、`recall`、`trace`、`traverse`），六个 `mcp__codegraph__` 工具（`graph_repos`、`graph_context`、`graph_impact`、`graph_trace`、`graph_describe`、`graph_describe_plane`）。有意不放行：`cypher`、`query`、`graph_cypher`（能写）；`search`、`hybrid`（会把查询文本发给 embedding 服务）；`snippet`、`graph_snippet`、`grep`、`graph_grep`（会返回文件原文，凭据文件也不例外，例如 `.drsg/env`、`.mcp.json`，或者没被 `.gitignore` 排除的 `.env`，所以继续经过分类器）；`ask`、`algo`、`deployed`；写入、挂载、attach、rebuild、digest 这类工具。不用通配符放行未来工具。这些工具上已有的 ask、deny 规则保留，并报 `conflict:`。批量 setup 复用同一个项目安装器。

在本目录执行；安装和 `apply` 会持久化修改配置，须先获部署授权：

```bash
bash ../setup.sh --project /path/to/project --bin /path/to/drsg --no-skills
# 或只更新这两组权限，不改 daemon 或 MCP 注册：
python3 workflow_permissions.py apply --user
python3 workflow_permissions.py apply --project /path/to/project
# 只读检查：
python3 workflow_permissions.py check --user
python3 workflow_permissions.py check --project /path/to/project
bash install.sh --audit
```

临时文件文案只覆盖当前任务的脚本、结果，以及已授权来源的非敏感统计和定位元数据；不授权新增敏感读取、原始敏感内容复制、清理其他任务文件、网络操作、部署、发布或脚本的其他副作用。精确 Edit 规则是路径授权，不是内容过滤器；自然语言文案不会把它变成内容过滤器。现有 Hook 和安全规则仍生效。工具 allow 不代替 Event 的 owner/车道校验，也不代替提交的来源、tree、分支和一次性授权校验。不增加通用 shell/解释器 allow；静态测试不证明真实 auto 分类器一定放行某条命令。

保留其他配置与 ask/deny，修复必需 allow 的重复项及带标记文案的漂移；拒绝损坏配置和符号链接文件。新文件为 0600，已有文件保留 mode。同文件中已知的 ask/deny 冲突保留，合并后仍以退出码 1 报告；配置非法或无法写入退出 2。`check` 不写文件。审计 L2/L4 检查这些文件里的规则缺失、重复、文案漂移和已知冲突，不冒充 managed/user/project 各层合并后的最终权限。冲突需人工处理，安装器不会删除限制。部署后重启会话；给真实项目安装是独立步骤，不属于隔离测试。

### 托管 Compact instructions

bundle 的 `setup.sh` 会管理项目 `CLAUDE.md` 中的 `# Compact instructions` 区块。以下独立选项只调整这个项目的指令区块，不安装或刷新记忆 hooks：

```bash
bash ../setup.sh --no-compact-instructions /path/to/project  # 退出
bash ../setup.sh --compact-instructions /path/to/project     # 恢复/更新
```

直接安装器也接受相同选项：

```bash
bash ./install.sh --no-compact-instructions /path/to/project
bash ./install.sh --compact-instructions /path/to/project
```

退出状态按项目真实路径计算，保存在 checkout 外的 `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/compact-instructions-opt-outs/`。项目退出期间，setup 和 audit 不会读取或改动该项目的 `CLAUDE.md`。PostCompact 交接记录的存储与 SessionStart 注入行为见仓库根目录 README。

### Superpowers 文档归档

`superpowers_docs.py` 合并项目 Hook 注册，并安装归档规则和精确 allow。直接安装器接受与 `setup.sh` 相同的单项目开关：

```bash
bash ./install.sh --no-superpowers-docs /path/to/project
bash ./install.sh --superpowers-docs /path/to/project
bash ./install.sh /path/to/project --bin /path/to/drsg --known-projects-file /path/to/projects.nul
```

`setup.sh --all-projects` 传入 NUL 分隔的项目清单，用于检查目录 basename 冲突。单项目安装时若项目发现不可用，registry fallback 只会给出警告，且只能检查当前项目；已知同名冲突则 fail closed。归属状态在 `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/superpowers-docs-state/`；状态缺失或错配属于审计漂移，只有归属记录明确证明由 kit 添加的 allow 才会删除。`install.sh --audit` 检查 CLAUDE.md 托管标记与展开后的规则、状态，以及固定 Hook 注册（包括功能退出和审核方自身项目）。它不审计 `permissions.additionalDirectories`，由用户按需设置。

固定 `PreToolUse` 注册的 matcher 是 `Bash|Write|Edit|NotebookEdit`。守卫会放行已知只读命令（`cat`、`head`、`tail`、非原位编辑的 `sed`、`grep`、`rg`、`ls`、`wc`、`sha256sum`、`cmp`、`diff`、`stat`、`cut`、`tr`、`nl`，以及查路径在不在的 `test`/`[`，例如 `test ! -e <归档>/x.md`）及只读 Git 子命令（`diff`、`log`、`show`、`status`），即使参数提到审核方路径。它检查可见的静态写入，例如 shell 重定向、`tee`、`cp`、`mv`、`touch`、`mkdir`、`rm`、`truncate`、`install`、`ln`、`sed -i`；写入审核方仓库时只允许落在当前项目的归档子树。审核方仓库中的所有 Git 写子命令都会拒绝：`add`、`am`、`apply`、`branch`、`checkout`、`cherry-pick`、`clean`、`commit`、`fetch`、`init`、`merge`、`mv`、`pull`、`push`、`rebase`、`reset`、`restore`、`rm`、`stash`、`switch`、`tag`、`worktree`。若命令明显涉及审核方、但目标无法证明安全，未知或动态命令会 fail closed。已安装的 Claude Code CLI 报告版本为 `2.1.284`；当前可用工具集未暴露 MultiEdit，因此 matcher 不包含它。

**覆盖边界：**解析器只能看到 Claude Code 传入的工具文本，无法检查所有间接副作用。`xargs` 可能转发或构造路径；被调用脚本可能在自身代码中写入审核方仓库，而命令文本没有显式路径；文件路径也可能在 Hook 检查后、命令实际执行前改变（TOCTOU）。因此该 Hook 不是沙箱，不能替代人工审查或操作系统/仓库权限。用户通过 `!` 执行的命令和 Claude Code 外部进程不会经过此 Hook，不能依赖它限制这些操作。

审核方路径缓存为 `${XDG_CACHE_HOME:-$HOME/.cache}/drsg/superpowers-docs/reviewer-cache.json`（可用 `XDG_CACHE_HOME` 改位置）。缓存只含配置路径、配置文件的 `st_dev`/`st_ino`/`st_mtime_ns`/`st_size` 签名及 reviewer realpath，不含凭据。缓存目录创建时使用 `0700` 权限，缓存文件使用 `0600` 权限，更新采用原子替换。每次调用仍会 stat 配置文件；只有签名匹配才复用缓存，签名变化或缓存不可用时重新读取配置。它与 `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/superpowers-docs-state/` 下的归属状态分开。

## 加入已有 daemon

如果目标地址已经有进程响应 `/health`，`install.sh` 会**加入**它，而不是启动第二个 daemon。之后所有项目都会进入同一个 `memory` plane，由各自的 `Project` 节点区分，recall 也可以跨项目访问。对已有项目重新运行时，安装器会在进程内部复用 `.drsg/env` 中的凭据，不打印 token、不将其放入命令行；它会刷新 `drsg-events`，保留已有 `drsg` 注册。若 `drsg` 缺失，安装器会把条目直接写进 `.claude.json`（token 经环境变量传入，不进命令行；保留文件权限，新建时为 0600；文件不是合法 JSON 时不动它，只打 WARN）。新项目加入不必传 `--token`：安装器读取 daemon 保存在 `${DRSG_MEM_DIR:-~/.drsg-memory}/env` 里的 token，经 daemon 验证通过后使用。`install.sh --audit` 会报告 `drsg` 条目里的 Bearer token 和项目 `.drsg/env` 不一致的情况（比 sha256，不打印任何一方的值）。只有那个文件不存在、或者属于另一个 daemon 时，才需要提供 token：

```bash
./install.sh /path/to/other-project --bin /path/to/drsg \
  --addr 127.0.0.1:7700 --token <the daemon's token>
```

如果某个项目之前安装到了**自己的 daemon**，先迁移它的 memory：

```bash
# 1. 从旧 daemon 导出
python3 migrate.py dump --api http://127.0.0.1:7701/rpc --token <old token> \
  --plane memory --out project-memory.json
# 2. 导入共享 daemon（按 external key 去重，从不覆盖）
python3 migrate.py load --api http://127.0.0.1:7700/rpc --token <new token> \
  --plane memory --in project-memory.json
# 3. 对共享地址重新运行安装器（幂等）
./install.sh /path/to/other-project --bin /path/to/drsg \
  --addr 127.0.0.1:7700 --token <new token>
# 4. 确认无误后，停止旧 daemon
./serve.sh stop
```

先备份两个数据库——停止 daemon，复制目录，再重新启动 daemon：`dump` 和 `load` 都要通过 RPC 访问它。`migrate.py` 会警告并跳过没有 external key 的节点；dump 输出会告诉你是否存在这类节点。

### 安全加载迁移 dump

`dump` 和 `load` 都接受 `--limit`（默认 `100000`），用于 `graph.seed`。源或目标 seed 被截断时退出码为 `3`；`dump` 不会创建或覆盖输出文件，`load` 会在写入节点前拒绝。`load` 只做加法：跳过目标上已有的节点 key，以及 src key、dst key、type 和规范化 properties 都相同的边，因此同一份 dump 可以安全重跑。正常 load 结束会用 `verify:` 汇总核对节点、边数量并给出 `PASS` / `FAIL`；任何写入失败或缺项都会退出 `1`。`load --dry-run` 会报告计划新增/跳过的数量，不写入数据。

```bash
python3 migrate.py dump --api <源端 RPC URL> --token <源端 token> \
  --plane memory --limit 100000 --out project-memory.json
python3 migrate.py load --api <目标端 RPC URL> --token <目标端 token> \
  --plane memory --limit 100000 --in project-memory.json
python3 migrate.py load --api <目标端 RPC URL> --token <目标端 token> \
  --plane memory --limit 100000 --in project-memory.json --dry-run
```

退出码：`0` 表示完成（或 dry-run）；`1` 表示节点/边写入失败或验证发现缺项；`3` 表示 seed 被截断。空 dump 仍沿用现有的 `nothing to migrate` 退出码 `1`。

`repair_dupe_key.py` 已删除：drsg 2.17 的 `digest.write` 会跳过已有 external key，`node.create` 会拒绝重复 key，因此不再需要这个修复工具。`setup.sh` 不会清理旧运行时文件；升级后可手动从 `~/.drsg-memory/tools/` 目录删除 `repair_dupe_key.py`。

## 使用另一台机器的 daemon（`remote.py`）

在没有 daemon 的那台机器上运行，前面是 SSH 隧道（[配置步骤](../README.zh-CN.md#审核方和执行方在两台机器上可选)）。`join` 从 stdin 读 daemon 的 token，验证后把 token、地址和 `DRSG_HOST` 写进 `~/.drsg-memory/env`（0600）；token 不会打印出来。

```bash
./remote.py join box                               # daemon 在 127.0.0.1:7700
./remote.py join box --addr 127.0.0.1:7801         # 隧道的本机端口不是 7700
./remote.py join box --again                       # 这台机器重装了，沿用原来的名字
./remote.py join box --addr hub.example:7700 --plain-http   # 在 VPN 内不走隧道：不加密
./remote.py status                                 # daemon 通不通，本机有哪些项目
./remote.py use local --reviewer /path/to/reviewer # 换成本机自己的审核方和记忆
./remote.py use hub                                # 换回另一台机器的；--yes 表示同意留下没关的 Event
```

之后 `install.sh` 从这个文件取地址和 token；它和 `serve.sh` 都不会在这台机器上启动 daemon，除非用 `use local` 切换过（[说明](../README.zh-CN.md#换成这台机器自己的审核方)）。切换会在这个文件里写 `DRSG_LOCAL=1`，并把换回来要用的内容存进 `~/.drsg-memory/reviewer-switch.json`。本机的 daemon 接过隧道的地址和 token，所以项目里的配置不变。

同一个脚本也用来让另一台机器查本机的代码图（[说明](../README.zh-CN.md#另一台机器的代码图)）：

```bash
./remote.py share-graph /path/to/app --to hub          # 在仓库所在的机器上；`hub` 是 SSH 名字
./remote.py drop-graph box:/path/to/app                # 在收到共享的那台机器上
```

`share-graph` 会经 SSH 运行 `remote.py add-graph`，后者不要手工运行。它把每张图存进 `~/.drsg-memory/remote-graphs/`（0600），并在 20000～29999 里选隧道在那一头的端口。本机代码图的登记表 `~/.drsg-memory/graphs` 不会改动。

## 重启不通的隧道（`tunnel-watch.py`）

在发起 SSH 隧道的那台机器上运行（[说明](../README.zh-CN.md#会自己恢复的隧道)）：

```bash
./tunnel-watch.py check                                # 有隧道不通时退出码为 1
./tunnel-watch.py install                              # 写 ~/.config/systemd/user/drsg-keep-tunnels.service
./tunnel-watch.py uninstall                            # 隧道继续运行
```

`run` 是给服务用的。在 agent 的沙箱里，`check` 可能连不上 systemd 或端口，请用普通终端。

## 修复 Project key 索引

只有在 `WHERE key(p) = …` 查不到 Project、但 `WHERE p.path = …` 仍能查到时，才使用 `repair_project_key.py`。`DRSG_PROJECT_DIR` 用来选择提供 `DRSG_API` 和 `DRSG_TOKEN` 的项目 `.drsg/env`，工具会使用其中的 daemon 地址。先运行 dry run 并检查它记录的节点和全部关联边。执行修复前，先停止 daemon、复制数据库目录作为备份，然后重新启动 daemon；工具的 `--apply` 需要通过 RPC 连接正在运行的 daemon。默认会在当前目录写入 JSON 快照，也可通过 `--snapshot` 指定路径。

```bash
DRSG_PROJECT_DIR=/path/to/project python3 ~/.drsg-memory/tools/repair_project_key.py \
  memory /path/to/project <project-key>
# 停止 daemon、复制数据库目录备份，再重启 daemon 后执行 apply。
DRSG_PROJECT_DIR=/path/to/project python3 ~/.drsg-memory/tools/repair_project_key.py \
  memory /path/to/project <project-key> --apply \
  --snapshot /tmp/repair-<project-key>.json
```

退出码：`0` 表示 dry run 或修复验证通过；`1` 表示修复后的验证失败；`2` 表示边或节点重建失败（根据输出中的快照和失败边恢复）；`3` 表示输入不安全、图数据已截断，或快照写入失败且尚未修改图。

## 选项

| 选项 | 默认值 | 含义 |
|---|---|---|
| `--bin <path>` | `$DRSG_MEM_BIN` 或 `drsg` | 要运行的二进制 |
| `--addr <host:port>` | `127.0.0.1:7700` | daemon 监听地址 |
| `--token <t>` | 复用或生成 | 显式 API token；已有项目自动复用 `.drsg/env`；新项目加入运行中的 daemon 时用 `~/.drsg-memory/env`，只有该文件不存在或属于另一个 daemon 时才需要 |
| `--l3-chat <name\|url>` | 空（关闭 L3） | preset 名称或兼容 OpenAI 的 base URL |
| `--l3-key-env <v>` | preset 自带的变量名 | 保存 LLM key 的环境变量**名称**（见下文） |
| `--l3-model <m>` | provider 自带的模型 | 与 endpoint 列出的内容完全一致的模型 id |
| `--l3-reasoning <e>` | 未设置 | `reasoning_effort`；`none` 可阻止 reasoning model 截断 JSON |
| `--restart-daemon` | 关闭 | 先停止已有 daemon（新 token 或新地址） |
| `--check` | 关闭 | 不安装任何内容；报告 hook 漂移，有漂移时退出 1（见下文） |
| `--audit` | 关闭 | 不安装任何内容；执行 5 层全量部署审计 |

## 运行 daemon

```bash
./serve.sh start|stop|restart|status
# 覆盖项：DRSG_MEM_DIR / DRSG_MEM_BIN / DRSG_MEM_ADDR / DRSG_MEM_TOKEN
# BIN 和 ADDR 会回退到 env 文件中持久化的值，因此不带参数的
# `restart` 也可以正常工作。
```

状态保存在 `~/.drsg-memory/`：`memory.drsg`、`env`、`serve.log`、`serve.pid`。

**修改 L3 key 后需要重启 daemon。** `start` 会把 env 文件中的 `KEY=VALUE` 对导出到 daemon 自己的进程环境；已经在旧环境下运行的 daemon 会继续发送空 key，`digest.run` 将返回 401。编辑完后运行 `./serve.sh restart`。

## 安装实际做了什么

1. 确保共享 daemon 正在运行，生成或复用 token。启用 L3 时，会在 daemon 启动**之前**把 key 的**值**写入 `~/.drsg-memory/env`，这样 `start` 才能导出它。
2. 把七个 Python hook 模板复制到 `<project>/.claude/hooks/`，包括由 SessionStart、UserPromptSubmit、SessionEnd 和 L3 digest 共用的 `drsg_hook_common.py`。全局 `event-poller.py` 则由 `setup.sh` 单独部署。
3. 写入 `<project>/.drsg/env`（`chmod 600`）——daemon 地址、token 和 L3 设置只包含 key 的**名称**。
4. 把 SessionStart / UserPromptSubmit / SessionEnd 条目合并到 `<project>/.claude/settings.local.json`，保留已有内容。
5. 注册两个 MCP server（项目级）：`drsg` 指向 daemon 的 `/mcp`，以及 `drsg-events`——本目录中的 stdio server，提供 `event_post` / `event_list` / `event_done` / `event_take`。第二个 server 有意独立：`Event` 和 `NOTIFY` 是本层建立在软 schema 图之上的约定，而不了解 Fact 的 engine 不应学习 Event 是什么。
6. **自检**：daemon 可访问、plane 存在、项目 key 能解析为 `Project` 节点，并且能通过 hook 自己的 recall query 读到临时 Fact。任何一步失败都会以非零状态退出并说明原因，而不是报告一个实际上什么都不会做的“成功安装”。

部署命令用途不同：`setup.sh` 部署全局 `event-poller.py`；`setup.sh --all-projects` 将 hook 模板（包括 `session_start.py`、`session_end.py`、`l3_digest.py` 及其同目录共享模块 `drsg_hook_common.py`）复制到已登记项目。

将 `.drsg/` 加入目标项目的 `.gitignore`。

## 安装是否仍然同步？（`--check`）

`templates/hooks/` 是规范版本并受版本控制；每个 `<project>/.claude/hooks/` 都是它的副本，而项目中的 `.claude/` 被 gitignore，因此部署的 hook 没有在任何地方被跟踪。多个安装共享一个 daemon 时，它们会无声地漂移。

```bash
./install.sh --check                    # plane 知道的所有项目
./install.sh /path/to/project --check   # 只检查这个项目（目录必须在前）
```

```
  ok    /path/to/project
  DRIFT /path/to/other-project
          user_prompt.py: 58c508dc != 311c8e74  （部署版本更新）
```

只要有任何漂移就退出 1，因此可以作为 CI 或 pre-commit gate。

漂移可能发生在**两个方向**，修复方式不同，因此报告会按 mtime 说明哪一侧领先，而不是猜测：

- **template 更新**——某次安装被遗漏。对该项目重新运行 `install.sh`。
- **deployment 更新**——有人直接编辑了 hook。把它复制回 `templates/hooks/` 并提交，**否则下一次安装会静默地将其覆盖**。这并非假设：这个选项正是因此而存在。

不带项目目录时，列表来自 memory plane 的 `Project` 节点——与 recall 遍历的是同一份列表。安装过但从未记录的项目在这里不可见，原因也正是它对 recall 不可见；这比再维护一份可能不一致的 registry 更有用。`install.sh --check` 和 `setup.sh --all-projects` 共用 `project_registry.py` 读取项目列表；它通过 `DRSG_PLANE` 选择 memory plane（默认 `memory`），`--env` 可选择 daemon 环境文件，而非使用默认文件。脚本可用 `--nul` 请求 NUL 分隔的路径：

```bash
python3 ~/.drsg-memory/tools/project_registry.py --nul
python3 ~/.drsg-memory/tools/project_registry.py --env <daemon-env-file> --nul
```

项目已安装的 hooks 与运行时模板不一致时，SessionStart 会通过一行人类可见提示给出带 shell 引号的刷新命令。它只报告漂移，不会自动运行安装器；请由用户执行提示中的命令。若 `drsg` 不在 `PATH`，加 `--bin <路径>`。

## 全量分层部署审计（`--audit`）

`--check` 仅比对 hook 文件与模板。实际部署中的漂移还可能发生在全局运行时工具、全局配置、项目 settings 或代码图状态中。`--audit` 执行完整的 5 层全量审计：

- **L0: 项目发现层**（`--all` 全量模式）：通过无代理连接从 memory plane 发现所有登记项目，异常时显式报错；
- **L1: 全局运行时工具层**：将 `~/.drsg-memory/tools/` 与 git `HEAD` 对应版本对比，校验执行权限；工作区未提交草稿单独做提示，不计为漂移；
- **L2: 全局规则与技能层**：核验 `~/.claude/AGENT-EFFICIENCY.md` 和 `~/.claude/CROSS-PROJECT-REVIEW.md`、skills、主分支工作流规则状态（启用、主动关闭或漂移）、全局 hooks，并校验 `settings.json` 的 `0600` 安全权限；
- **L3: 项目钩子层**：比对各项目 `.claude/hooks/*.py` 哈希与执行权限；
- **L4: 项目设置与文档层**：核验各项目 `.claude/settings.local.json` 注册、`.drsg/env` 凭据、`CLAUDE.md` 跨项目 Event 引导块，以及 `~/.claude.json` 里该项目是否注册了 `drsg` 和 `drsg-events` 两个 MCP server（local 或 user 范围；设了 `$CLAUDE_CONFIG_DIR` 时读 `$CLAUDE_CONFIG_DIR/.claude.json`，给了 `--claude-dir` 时读那个目录下的）。缺哪个就报哪个，并给出补注册的命令。另外报告该项目的 pre-commit 钩子（completeness-guard 已启用、自定义钩子或没有），按 git 实际找钩子的目录查，设了 `core.hooksPath` 的也算；这一行只做提示，不会让这一层失败；
- **L5: 代码图健康层**：检查代码图 daemon 运行健康状态与 `.mcp.json` 端口匹配，正确将按需待机识别为正常状态。

```bash
./install.sh --audit                    # 跨项目执行 5 层全量部署审计
./install.sh /path/to/project --audit   # 仅审计单个项目
python3 audit_deployment.py --all --json  # 结构化 JSON 输出
```

若有特定项目无需安装 kit（如纯静态博客），可在该项目根目录下放置 `.drsg/audit-skip`，审计时将明确标为 `[SKIP]` 而不判定为失败。

## 它是否正常工作？（`analyze_recall.py`）

两个读取 hook 都会在 `<project>/.drsg/recall.jsonl` 追加一行 JSON，记录排名结果、注入内容、成本和耗时。写入永远不会使会话失败；记录是在决策完成后写入的。

```bash
python3 analyze_recall.py            # daemon 知道的所有项目
python3 analyze_recall.py --since 14
```

它会把每次注入与 transcript 中紧随其后的回复配对，并报告：

- **utilization**——注入的 Facts 中，有多少被回复显式使用；
- **cross-project**——借自其他项目的 Facts 是否以接近本地 Facts 的比例被使用，这是判断共享是否值得消耗 token 的唯一诚实方式；
- **dead facts**（反复注入但从未使用）和 **never-injected facts**（措辞与真实 prompt 不匹配）；
- **cost**——注入的字符数、briefing/protocol 的拆分以及 hook 延迟。

utilization 是一个 proxy，脚本也会明确说明这一点：它会把仅仅确认某条 memory 的回复计算进去，也会漏掉通过预防某件事而发挥作用的 memory——工具链事实成功时，看起来和一个本来就不会失败的构建完全一样。把它看作下限和趋势。少于 30 个有记录的会话时，脚本完全拒绝下结论。

**对照臂**是唯一随机化的读数。15% 的 prompt 照常排序、照常记录，但不注入；`session_end.py` 记下每个 prompt 的工具调用数和错误数。成对那一行取两臂都有数据的会话，数「treated 错误率高于 suppressed」和反过来的会话各有多少，再拿这个差去和「在每个会话内部打乱臂标签」之后的同一个数比（打乱 2,000 次，固定随机种子）：

```
  paired all errors  : treated worse in 57, better in 22, tied 6  → permutation p=0.091 (shuffled labels expect worse−better +20.1)
```

打乱后的期望值不是 0：suppressed 臂样本小，单凭运气错误率就更常是 0，所以即使毫无效应，「treated 更差」也会占多数。要看 `p`，不要看原始计数。

## 发待办（`event.py post` / `event_post`）

执行方的阶段评审/验收流程及一次性提交授权边界见[全局分发规范](../claude/CROSS-PROJECT-REVIEW.md)（安装为 `~/.claude/CROSS-PROJECT-REVIEW.md`，按需读取）；本 README 只说明 Event 操作机制。

`event.py post` 和 MCP 工具 `event_post` 共用同一份实现。传给 `event_post`、`event_list` 和 CLI 的项目路径可以使用 symlink 别名，程序会自动解析到真实路径。MCP 工具不接受把本会话所在的项目当收件方：Event 是给别的 agent 的，要在本项目记住什么就写 Fact，要告诉用户就直接回复。待办带上代码图符号和动词，收方会在它下面看到一行 `↳ graph first:`。如果是 handoff，summary 读起来像在改一个判断（守卫、过滤、跳过、暂停这类），而动词不是 `impact`，回复末尾会多一行建议。Event 照常发出。

回复某条待办时，可在 MCP 参数中传 `reply_to`，或在 CLI 中用 `--reply-to <event-key>`：

```bash
python3 ~/.drsg-memory/tools/event.py post /path/to/reviewer-project \
    "验收通过：已完成检查" --kind notice --reply-to evt-my-project-1791620000-a1b2c3
```

目标必须是一条由本次 recipient 发出、且 `NOTIFY` 收件方为当前项目的 Event。旧 Event 未保存精确发件路径时会拒绝关联，并显示提示：

```text
reply_to 指向的 Event 是旧格式（没有 from_path），无法核对来源；请去掉 reply_to 重发，正文里写明在回复哪一条。
```

目标不存在或关联路径不符时会提示核对 key，或去掉 `reply_to` 重发。该字段只在唤醒提示和 `event_list` 中添加关联信息，不授权任何操作，也不会关闭原 Event；原 Event 仍由 owner 调用 `event_done` 关闭。双方都需部署新版 `drsg-events` runtime 并重启 Claude Code 后再使用 `reply_to`。手动部署时请在自己的 shell 用 `!` 前缀运行 setup 命令。

发续单时可以顺带关掉自己之前发的那条单：MCP 参数传 `supersedes`，或在 CLI 中用 `--supersedes <event-key>`。工具先发新单，成功后才把旧单置为 `done` 并记下 `superseded_by=<新 key>`，回复末尾多一行 `superseded <旧 key>: done`。典型用法是对方卡住后发的「现在继续」：不带它的话，同一件事会同时挂着两条单。

```text
event_post recipient=/path/to/other-repo summary="现在继续：…" kind=handoff
           reply_to=<对方报告被拦的 notice> supersedes=<你最早发的派活单>
```

```bash
python3 ~/.drsg-memory/tools/event.py post /path/to/other-repo \
    "现在继续：按新计划做" --supersedes evt-other-repo-1791620000-a1b2c3
```

只能取代仍是 `open`、由本项目发出（保存的 `from_path` 就是本项目）、并且发给同一收件方的单；其他情况（包括没有 `from_path` 的旧单）一律在写入前拒绝。取代不检查收件方的 owner 租约：发件方是在撤回自己的单，不是在处理它。关旧单失败时新单照样保留，报错里写出两个 key，由收件方手动关旧单。`event_list` 会在新单下面显示 `↳ 取代 <旧 key>`。

这些约束用于避免静默失败：收件方按 `Project.path` 匹配，不依赖可能被重复 key 遮蔽的节点；Event 节点与 `NOTIFY` 边必须一起写入；关闭时使用 `key(e)`，因为 `e.key` 可能不报错但一条也匹配不到。时间戳用 Unix 整数秒，ISO 字符串可能静默比较为 false。Event 与 Fact 分开，是因为召回会排序并丢弃内容，而待办必须完整送达。使用 MCP 工具而非手写 Cypher，才能把 Event 节点和 `NOTIFY` 边一起创建。代码图的 `symbols` 和 `verb` 要放在对应字段：`summary` 会截到 80 字符，符号 key 放进去可能丢掉识别所需的尾部。接收不需要调用工具；agent 会话也不能通过 Bash 运行 `event.py`，Event 由 hook 和 poller 的既定路径送达。

```bash
python3 ~/.drsg-memory/tools/event.py post /path/to/other-repo \
    "粘性取号缺代理判断" --symbol getSchedulableAccount --verb context
```

```
posted evt-other-repo-1791400000-1a2b3c to /path/to/other-repo
↳ graph first: context `…getSchedulableAccount` (plane other-repo)
  (resolved against plane other-repo)
advice: this reads like a change to a judgment ('判断') — verb=impact lists every caller by distance; context walks one hop
```

改动要落到所有做同一个判断的路径上时，用 `--verb impact` 重发。

### 另一台机器上的项目

几台机器可以共用一个 daemon。用别人 daemon 的那台机器在 `.drsg/env` 里写 `DRSG_HOST=<机器名>`，它的项目存成 `<机器名>:<目录>`；daemon 所在机器上的项目仍是裸路径。收件方照存储的写法填：

```bash
python3 ~/.drsg-memory/tools/event.py post box:/path/to/project "请看一下 X" --kind notice
```

- 在加入的机器上，裸路径可能指它自己的项目，也可能指 daemon 旁边的项目。两边都有时拒发，要写成 `box:<目录>` 或 `hub:<目录>`（`hub` 永远指 daemon 所在的机器）。
- `event_reply` 不用写地址，它会回到 Event 来的那台机器。
- `setup.sh --all-projects` 和审计只处理本机的项目。

### 随 Event 一起走的文件

到了另一台机器上，`ref` 里的路径没有用，所以文件可以跟着 Event 走（`event_files.py`，存成 Event 旁边的 `EventFile` 节点）：

- `event_post` 和 `event_reply` 可以带 `attach`（本项目里的文本文件或目录，最多 20 个文件、每个 1 MiB）。收件方在另一台机器上时，`ref` 里点到的本项目文件会自动附上。
- `candidate: {"files": [...], "force_paths": [...]}` 把这些文件未提交的状态发去评审：以 HEAD 为基础算出的 tree，加上一个 Git pack，只含远端仓库没有的对象（最多 16 MiB）。不会暂存任何东西。
- 仓库没有远端，或设了 `git config drsg.candidate diff` 时，只发 diff，每处改动带前后十行：不发 pack，也不发它下面的提交。原来就有、看起来像凭据的值会在 diff 里打码。文件里有跨行的凭据（例如私钥）时拒发：把它从候选里去掉，由你自己提交。
- 两种方式都会拒绝可能含凭据的文件和看起来像凭据的内容；候选还会检查它下面那些远端没有的提交。和其他凭据检查一样，只看文件名和形状，可能漏掉。
- 收件方调用 `event_fetch(event_key)`。文档落在 `.drsg/inbox/<event-key>/`。带候选时用 `repo` 传本机的克隆：只往里加 Git 对象，返回里写明查看和测试这棵 tree 的 `git diff`、`git archive` 命令。
- 关闭 Event 会删掉 daemon 里的这些文件，所以要先取再关。
- `scripts` 只有审核方项目能用：文件会附上，sha256 记在 Event 里，供 `ego-script-guard.py` 查找（见下文）。写 `withdraw:<sha256>` 代替文件，就是撤回批准。

## MCP Event 列表（`event_list`）

`event_list` 可选整数参数 `limit` 范围为 1–200。`status="all"` 默认返回最新 20 条 Event：先按相同收件方过滤条件执行有界计数查询，再最多取 `limit` 条。计数可用且有更多记录时，追加 `另有 N 条未列出，传 limit 看更多`。计数查询报错或返回非整数时，改取 `limit+1` 条；确实超出时追加不带数量的 `还有更多未列出，传 limit 看更多`。daemon 支持的计数投影为 `count(*)`。

`limit` 只对 MCP 的 `status="all"` 生效。`open` 和 `done` 仍使用原有按状态过滤、过滤后再 LIMIT 的 `STATUS_CAP` 行为，传入的 `limit` 会被忽略。`event.py list` CLI 行为不变。

### 提交授权工具（`commit_auth_post` / `commit_auth_apply`）

候选 MCP 工具 `commit_auth_post` 接收 `recipient`、40 位 `tree` 和
`parent`、显式的 `target_branch`、精确的 `files`、始终存在的 `force_paths`（为空时写 `[]`），以及
逐字 `message`。分支名只需合法，不限于 main/master；但对应分支 ref 必须指向授权的 parent。它会从 parent 用临时 index 重算 tree；临时索引的 Git 命令会加
`-c core.hooksPath=/dev/null`，避免审核时执行收件仓库的钩子。`git add` 仍会向收件仓库写 blob 对象，因此 auto 模式可能把它判为跨项目写入。
只有列在 `force_paths` 中的路径才使用 `git add -f`；该列表必须是 `files` 的子集。

授权字段存于 Event 的结构化属性。工具和 Event 都不认证用户身份：唯一授权依据仍是
用户全局 `CLAUDE.md` 例外。`commit_auth_apply` 只接收
`{"event_key":"<key>"}`；它自行读取 Event，校验 open handoff、tree 前缀和
`NOTIFY` 收件 Project path，然后核对 parent 和授权 tree。只有临时 index 预检匹配后
才会触碰执行方正式 index；正式 index 起始 tree 必须等于 parent。正式暂存前，工具只检查
Git 实际生效的钩子目录（`core.hooksPath`；未设置时用
`git rev-parse --git-path hooks`），解析符号链接并计算活动提交钩子的 SHA-256。只有
列入固定白名单的 kit pre-commit 钩子放行；其他可执行提交钩子会在正式暂存前被拒，并列出
钩子名和解析后的路径。之后照常执行 `git commit` 并运行获准钩子；禁止使用
`--no-verify` 或 plumbing 命令。钩子失败就停止、不重试，并报告钩子输出（可识别的密钥值会先打码）。
提交后核对 `HEAD^`、`HEAD^{tree}` 和逐字提交信息；若钩子或竞态导致不符，提交会留在本地并报告，
工具不会自动 reset 或 amend。提交没有发生时（比如被钩子拦下），工具会把正式 index 恢复到授权的 parent tree：文件不再处于暂存状态，下一次 `commit_auth_apply` 可以直接重来，报错末尾是 `formal index restored to authorized parent tree`。HEAD 已经变了时什么都不动，并在报错里说明；恢复失败时，报错会提示运行 `git reset --mixed HEAD`。成功时最后一行是
`receipt: post kind="notice" to <审核方> with reply_to=<event-key>`，写明提交回执发给谁，执行方不用去读 `commit-auth.json`。工具不会 push、开 PR、打 tag/release，也不会关 Event；校验成功后，
由执行方 Event owner 再调用 `event_done`。

auto 模式若拦截任一授权动作，立即停止。不得切换到 Bash 或另一个 MCP 工具重试同一
tree；反向切换也禁止。

在 Codex 里，`commit_auth_apply` 只对用 `codex --no-daemon` 启动的会话开放，`commit_auth_post` 不开放。

两个工具默认关闭，要你自己在 `~/.drsg-memory/commit-auth.json` 里写明审核方项目才会开启；setup 不会写这个文件。
开启后，`commit_auth_post` 只能在这个项目里运行，`commit_auth_apply` 只接受 `from_path` 等于这个项目的 Event。
它挡的是别的会话误发的授权，不防本机上有意伪造的进程。

开启（把路径换成你的审核方项目）：

```bash
! printf '{"reviewer": "%s"}\n' /path/to/reviewer-project > ~/.drsg-memory/commit-auth.json
```

审核方和执行方在两台机器上时，两边都要有这个文件，内容是同一行，写审核方项目在记忆里的地址：项目在 daemon 那台机器上写 `/path/to/reviewer-project`，在 `box` 上写 `box:/path/to/reviewer-project`。这时 `commit_auth_post` 还要传 `repo`，也就是 `event_fetch` 放入候选的那个克隆：tree、父提交和文件清单在那里核对，分支和 HEAD 由执行方机器上的 `commit_auth_apply` 核对。候选是 diff 时不传 `repo`：授权必须和随 diff 来的 tree、父提交、文件清单一致，tree 由 `commit_auth_apply` 重算。

想让授权过的提交不再弹权限确认，只在 `~/.claude/settings.json` 里放行 apply 这一个工具。
Bash 的 `git commit` 仍保留 `ask` 规则，照样会问你：

```bash
! python3 -c 'import json,pathlib; p=pathlib.Path.home()/".claude/settings.json"; d=json.loads(p.read_text()); a=d.setdefault("permissions",{}).setdefault("allow",[]); assert isinstance(a,list), "permissions.allow is not a list; edit manually"; t="mcp__drsg-events__commit_auth_apply"; a.append(t) if t not in a else None; p.write_text(json.dumps(d,ensure_ascii=False,indent=2)+"\n")'
```

整行粘贴。终端把它折成几行时，Python 会报 `IndentationError`；这时把 `python3 -c`
后面的参数存成文件，再运行那个文件。

关闭：删掉 `~/.drsg-memory/commit-auth.json`，再从 `permissions.allow` 里去掉 `mcp__drsg-events__commit_auth_apply`。

## Event 同步正文接力（`event-wake-relay.py`）

poller 在更新本地 seen 之前持久暂存待接力 Event 的 key。全局同步 PostToolUse、UserPromptSubmit 通过 additionalContext 补正文；Stop 通过 block/reason 补正文，包括 stop_hook_active=true。因此异步空唤醒之后可以自动取得任务，不要求用户再说“继续”。原 asyncRewake 信号、kick、租约优先级、renudge 时间和其他 Stop 守卫保持不变。

每个 pending 文件最多 64 KiB，只存身份/key，不缓存 Event 正文或凭据。输出前重新查询这些 key 的当前 open 状态，并复核项目、session、PID、启动时间、租约、车道和 claim。正文最多 8192 字符；放不下的条目保持 pending，提示使用 drsg-events 的 event_list 工具读取本项目待办。无 pending 不增加 RPC。注册 timeout=3 秒，内部总预算为 2 秒。

同步 write/flush 成功只消费这一代接力资格，不是模型收件凭证，更不是 Event done。异步正常时仍可能多一次同步补充：已在处理就继续，不要重做。输出后崩溃允许重复。Stop 在输出前单独持久预留阻止结束的预算；输出或落账失败不会对同一代无限 block，后续工具/用户回合仍能恢复 pending。RPC、状态或格式出错时静默放行，不发无法复核的旧正文；API/模型不可用或永远没有后续 hook 时不保证自动恢复。SessionEnd 只清理匹配实例，已死实例的旧状态 14 天后清理。

正文输出之后，接力还会给没有送达标记的 Event 写上 `seen_at`、`seen_by`。所以空闲会话被唤醒接单时，发件方的 `event_list` 会从 `unseen` 变成 `seen 2m ago`，各种 agent 都一样。这一步只尽力而为：一次请求，最多 0.5 秒，失败只是少了标记。因此 `unseen` 只表示还没有标记，不表示没人收到。

在 kit 仓库根目录运行以下验证，不部署：

```bash
bash tests/event-wake-relay.sh
bash tests/event-wake-relay-mutations.sh
RUN_EVENT_WAKE_RELAY_NATIVE=1 bash tests/event-wake-relay.sh
python3 -I tests/event-wake-relay-mutations.py --control survivor
python3 -I tests/event-wake-relay-mutations.py --control broken
```

最后两条预期分别退出 1、2，不算自检成功。未显式启用 native 时明确 SKIP；原生探针要求下方 A1 绑定的 CLI 哈希，不调用真实模型、不修改 CLI 或真实设置。原生探针的 --production 选择真实接力实现，不使用 A1 合成格式化器。RELAY_MUTATION_TRACE 仅供测试确认已进入用例，不是运行时配置。

安装更新是另一件事，会写持久用户配置。必须得到用户明确批准后，才在 kit 根目录执行：

```bash
bash setup.sh --no-skills
```

之后重启 Claude Code 会话。全新安装的 --no-event-poller 同时跳过接力注册；该参数不会删除已存在的 hook。回滚时通过 /hooks 只移除命令含 event-wake-relay.py 的三个同步注册，保留 event-poller.py 和其他全部守卫，再重启会话。没有注册的旧 pending 文件不会自行执行。不要覆盖整份 settings，也不要回滚 seen/done/schema 数据。普通 setup 会重新启用这些注册；L2 audit 会报告缺失或配置错误。程序不自动回滚。

## 待办轮询（`event-poller.py`）

`setup.sh` 会把它注册成 `~/.claude/settings.json` 里的四个**全局** hook（`--no-event-poller` 可跳过）。之后每个会话每 15 分钟查一次本项目的待办 Event，**轮询本身不调用模型**；只有出现本会话还没通知过的待办时，才唤醒模型。

- **为什么不调用模型。** `SessionStart`、`Stop` 和 `StopFailure`（这一轮因 API 错误结束）用 `asyncRewake` 方式运行它：Claude Code 让它在后台跑，只有退出码是 2 时才唤醒模型。没有新待办的轮次只是睡眠、通过 RPC 问 daemon，什么都不输出。固定唤醒指引是一条完整、精确匹配的规则行；旧的 80 字符预算已不适用：
  `按 Event 流程处理：handoff 直接处理；收到审核方发来的、无需后续执行的普通通过判定 notice（如 summary 以「验收通过：」开头），只关闭该判定 Event，不回“已收到”回执；收到交付方回执或评审请求时，按 ref 审阅，对原发送方发出判定后关闭该交付 Event；要求返工/继续执行或带提交授权的 handoff 不适用普通通过 notice 的只关闭规则，仍按相应流程处理；commit/push/PR 等仍先等用户确认。`
  收到无需后续执行的普通通过判定 notice，只调用 `event_done` 关闭，不发“已收到”回执；本项目作为审核方收到交付方回执或评审请求（`notice` 或 `handoff`）时，按 `ref` 审阅，向该 Event 的原发送方发出判定，再关闭原交付 Event。返工、补条件及带提交授权的 handoff 仍须按各自流程执行/核验，不能只关闭。这些示例不授予提交、部署、外发或其他工具权限。Event 字段、owner/lease 提示、graph hint 和再提醒内容仍单独渲染。接力文本总长仍限 8192 字符；超预算的 Event 保持 pending，并提示使用 `event_list`。
- **每个项目只有一个轮询，靠租约保证。** 同一目录开两个会话时，两边都会去处理同一条 Event。所以轮询权是一份租约，记的是会话和它的 Claude Code 进程（pid 加启动时间），而不是轮询进程持有的文件锁。原因是：轮询进程要退出才能唤醒模型，锁如果随进程一起释放，就会在第一个会话刚开始干活时把项目交给另一个会话。持有者的进程消失后，等待中的会话一分钟内接管；不论持有者是正常退出（`SessionEnd` 会释放租约），还是被强行结束。被挂起（`Ctrl+Z`，状态 `T`）或成了僵尸进程的持有者也算已经不在：它已经处理不了唤醒。持有者进程还活着、但它的轮询进程死了（被杀或崩溃：`<会话>.<pid>.pid` 里记的进程已经不在）时，租约超过 `EVENT_POLL_LEASE_STALE` 秒（默认是 5 个 `EVENT_POLL_TICK`，即 300 秒）没刷新就会被接管。轮询进程为唤醒模型而退出时会先删掉这个文件，所以正在处理唤醒的会话不管做多久都不会被抢。持有者只是空闲、轮询还活着时，不会自动接管，要用 `event_take` 或 `--take`。
- **后台会话让给前台会话。** 后台会话（`claude --bg`，挂在 `claude bg-pty-host` 下）里 `/exit` 只是 detach，进程还活着，租约也就一直占着。Claude Code 不对外暴露「有没有客户端连着」，所以只要持有者是后台会话，同项目的前台会话一分钟内就会接管——你正 attach 着的后台会话也一样。后台会话之间不互相抢。`claude stop <id>` 仍会立即释放。
- **由 `Stop` 重新拉起。** 唤醒后轮询进程就退出了，下一次 `Stop` 会再把它启动起来；如果它已经在运行，这次 `Stop` 拉起的进程会立刻退出。
- **仍未关闭的 handoff 只再提醒一次。** 首次唤醒后，如果 handoff 仍处于 open 状态，等待 `EVENT_POLL_RENUDGE` 秒（默认 `1800`）会再通知一次。可在 poller 的环境中设置 `EVENT_POLL_RENUDGE=600`，改为十分钟。单独的提醒会说明已等待多久，并要求继续现有工作，或发 notice 告诉发件方正在等什么。这是同一条 Event 的一次重试，不是新 Event，也不改变租约；notice 不会重复提醒。
- **发件方会踢一下。** `event.py post()`（`drsg-events` 的 MCP 工具也走它）写完 Event 后，如果收件项目的状态目录存在，就 touch 其中的 `kick` 文件。等待中的轮询进程每秒 stat 一次这个文件（`EVENT_POLL_KICK_STEP`），一变就立刻查 daemon，所以空闲会话一两秒内就能看到新 Event，不用等下一次 15 分钟的定时查询。只在同一台机器上有效；没踢到时仍由定时查询兜底：平时 15 分钟一次，图里有别的机器的项目时 60 秒一次（`EVENT_POLL_REMOTE_INTERVAL`，单位秒）。
- **出错时不出声。** 没有 `.drsg/env`、daemon 没起来、返回结果不对，都只记日志，下一轮再试，不会唤醒模型。
- **一次性会话不轮询。** 会话自己那个 Claude Code 进程的命令行里有单独一项 `-p` 或 `--print` 时，不拿租约、不起轮询，`poller.log` 记一行 `diag branch=skip_non_interactive`。只认这一种写法：不带 `-p`、但输入输出不是终端的运行，以及 Agent SDK 起的会话，不在覆盖范围内，在装了 kit 的项目里可能卡住；临时办法是加 `--settings '{"disableAllHooks": true}'`。验证：在这样的项目里跑 `timeout 60 claude -p --model haiku "Reply with the word ok."`。
- 状态和日志在 `~/.drsg-memory/poller/<项目哈希>/`（`lease.json`，用了车道时还有 `lease.<车道>.json` 和 `claims.json`；`<会话>.<pid>.seen.json`、`<会话>.<pid>.pid`、`poller.log`；`<pid>` 是 Claude Code 进程）。测试时可以用 `EVENT_POLL_INTERVAL`、`EVENT_POLL_TICK`（单位：秒）调短间隔；`EVENT_POLL_FAKE` 指定一个存放 Event 的 JSON 文件，轮询脚本改读它、不问 daemon；`EVENT_POLL_OWNER_PID` 在轮询脚本和 hook 的 owner 行里代替 Claude Code 进程，值不是数字时忽略。以 `…/claude/versions/<n>` 形式运行的后台会话，这个进程有意认它的父进程 `claude bg-pty-host`（一个会话一个，2026-12-05 实测）；只有一次性会话判断看会话进程本身。
- 接管后，上一个会话被唤醒但还没关掉的 Event 会重新通知一次；把租约拿回来的会话也一样。轮询脚本分不清「做了一半」和「做完了、在等用户确认」，所以唤醒提示里要求先看工作区。
- **一个 owner，所有会话都看得见。** 持有租约的会话就是这个项目的 Event owner，只有它会被唤醒去处理。两个终端 `--resume` 同一个会话 ID 是两个进程，只有其中一个持有租约；它退出时不会停掉另一个进程的轮询，另一个一分钟内接管，并把所有未关的 Event 重新通知一次。每个会话照样会列出未关的 Event（启动时和提问前），最上面多一行说明本会话的身份：

  ```text
  本会话是这个项目的 Event owner：按 Event 流程处理。
  Event owner 是会话 f8e05069（pid 3651），本会话只读：……不要执行这些 Event；本会话调 event_done 会被拒绝，用户明确要求本会话接手时才带 force。……
  现在没有 Event owner（只是当前快照）。轮询器通常会在几秒内取得租约并稍后唤醒本会话；收到那次唤醒后，以它为准。在那之前本会话只读，不要执行这些 Event。
  ```

  owner 的会话记录（`~/.claude/projects/<项目>/<会话>.jsonl`）一小时以上没有更新时，这一行会写明空闲多久：`Event owner 是会话 f8e05069（pid 3651，已空闲 5 小时）…`，车道写成 `any-auto-register（会话 f8e05069，已空闲 5 小时）`。VS Code 窗口关掉后，丢掉的终端进程还活着，租约也就一直占着：用 `Terminal: Attach to Session` 找回那个终端执行 `/exit`，或者结束那个 pid，本会话的轮询就会接管。

- **车道：按发件项目分给几个 owner。** 很多项目都往这里发 Event 时（比如审核方），可以给每个发件项目开一个会话。启动时用 `DRSG_EVENT_LANES` 写上发件项目的名字（发件方的目录名，即 `event_list` 里的 `from_project`），这个会话就只会因为这些项目的 Event 被唤醒，也只能关这些 Event。没设这个变量的会话是默认车道，处理其余所有发件项目：

  ```bash
  DRSG_EVENT_LANES=any-auto-register claude
  DRSG_EVENT_LANES=drsg-harness-kit,sub2api claude
  claude
  ```

  **后台会话怎么声明车道。** 用 `--settings` 传 `DRSG_BG_LANES`（和 `DRSG_EVENT_LANES` 一样用逗号分隔）：

  ```bash
  claude --bg "<任务>" --settings '{"env":{"DRSG_BG_LANES":"sub2api"}}'
  ```

  `DRSG_EVENT_LANES=sub2api claude --bg` 不生效：后台会话跑在后台服务下面，运行中的服务不接受调用方的环境。所以后台会话不认 `DRSG_EVENT_LANES`，没声明就是默认车道；SessionStart 的车道行会写明来源，例如 `当前声明车道 sub2api（后台会话：本会话声明）`、`默认车道（后台会话：默认，未声明 DRSG_BG_LANES）`。限制：

  - 后台服务自己的环境里带了 `DRSG_BG_LANES` 时，声明同一个值的会话和继承的分不开：落默认车道，车道行会明说。停掉服务，再从不带这个变量的 shell 启动（停服务会影响正在运行的后台会话）：

    ```bash
    claude daemon stop --any
    env -u DRSG_BG_LANES claude --bg "<任务>" --settings '{"env":{"DRSG_BG_LANES":"sub2api"}}'
    ```

  - 状态栏把后台会话的车道显示为 `lane(bg):…`，认不出时为 `lane(bg?):default`。旧版 kit 写的状态栏命令由 `setup.sh` 升级，或手动执行 `~/.drsg-memory/tools/lane-statusline-config.sh enable`。
  - `claude stop` 之后在前台 `--resume`，车道跟那个 shell 走。
  - `claude-model-picker.sh` 对 `--bg` / `--background` 不提供车道菜单。
  - 升级 kit 时已经在跑的后台会话，可能继续占着从服务继承来的车道租约，重启它们才会放开（`claude respawn --all`）。

  每条车道一份租约（`lease.<车道>.json`，规则和 `lease.json` 相同）。某个发件项目的车道没有活着的 owner 时，它的 Event 回落到默认车道，所以车道会话退出后，它的 Event 会被接管并重新通知。一条 Event 第一次唤醒了哪条车道，就留在哪条车道（记在 `claims.json`），直到那条车道没有活着的 owner：后启动的车道会话拿不走默认会话已经在做的 Event，只接这个发件项目之后发来的。谁都不声明车道时只有 `lease.json`，行为不变。用了车道时，身份说明是这几种：

  ```text
  本会话是车道 any-auto-register 的 Event owner：只执行待办轮询唤醒你处理的 Event；列表里其他 Event 只读，不要执行，也不要 event_done。
  本会话是这个项目的 Event owner：按 Event 流程处理。车道 any-auto-register 的 Event 归各自的车道会话，本会话对它们只读：不要执行，也不要 event_done。
  本会话声明的车道 any-auto-register（会话 f8e05069）由别的会话持有，本会话只读：不要执行这些 Event。owner 退出后，本会话的待办轮询会接管并唤醒你。
  本会话声明的车道 sub2api 现在没有 Event owner（只是当前快照）。轮询器通常会在几秒内取得租约并稍后唤醒本会话；收到那次唤醒后，以它为准。在那之前本会话只读，不要执行这些 Event。
  ```

  没有任何会话持有默认车道（`lease.json`）时，车道会话的这一行末尾还会多一句：`默认车道现在没有 Event owner：没有车道的发件项目发来的 Event 不会唤醒任何会话；要有人处理，开一个不声明车道的会话。` 只开车道会话、没开默认会话时，其余发件项目的 Event 没人处理，这句就是用来提醒这一点的。

  车道名只能用字母、数字、`.`、`_`、`-`，其他写法会被忽略。名字写错不会报错：那条车道永远等不到 Event，发件项目的 Event 都落到默认车道，所以名字要从 `from_project` 照抄。手动把某条车道的租约挪到你的会话（只能由用户本人运行，PreToolUse 钩子会拦住 agent）：

  ```bash
  python3 ~/.drsg-memory/tools/event-poller.py --take --lane any-auto-register
  ```

  在会话里也可以直接对 agent 说「接管 any-auto-register 车道」，它会调 MCP 工具 `event_take`（会话只声明了一条车道、或没声明车道取默认车道时，`lane` 可省）。它只能抢本会话启动时声明过的车道；别的车道、或车道会话去抢默认车道，都会被拒绝，什么都不写。原 owner 变成只读，它已经被唤醒处理的 Event 可能会被处理两次。

关 Event 是硬拦，不只是提示：项目（`CLAUDE_PROJECT_DIR`，没有就是当前目录）有活着的 owner、而调用方是另一个 Claude Code 进程时，`event_done`（MCP）和 `event.py done` 都会拒绝，什么都不写。没有活着的 owner，或者从普通 shell 里运行（上面没有 Claude Code），照旧能关。用了车道时，核对的是这条 Event 所属车道的 owner，拒绝信息里会写出车道（`Event owner of <项目> lane <车道>`）。发给别的项目的 Event 也会拒绝，从普通 shell 里运行也一样，所以拿错 key 什么都关不掉（`refused: <key> is addressed to <项目>, not to <本项目>`）；发件方也不能关自己发出去的 Event。带 `force` 时两项都不核对。在 agent 会话内，关闭待办必须使用 MCP 工具 `event_done`（接管时带 `force: true`）；在会话内通过 Bash 跑 `event.py done` 会被 PreToolUse 钩子拦截拒绝。人类在终端独立操作时，可以带 force 关：

```bash
python3 ~/.drsg-memory/tools/event.py done <event-key> --force
```

它拦不住非 owner 改代码，拦的是第二个会话把同一条待办做完关掉。

## 每来一条 Event 运行一次 agent（`event-runner.py`）

给没有 kit 钩子的 agent 用（[配置步骤](../README.zh-CN.md#其他-agentopencode以及任何支持-mcp-的)）。它以自己为会话使用上面的轮询：运行期间持有租约；别的活会话持有时什么都不做；Ctrl-C 或 SIGTERM 时交还。一次只运行一条命令；一条 Event 只通知一次，handoff 过了 `EVENT_POLL_RENUDGE` 秒还没关会再通知一次。

```bash
python3 ~/.drsg-memory/tools/event-runner.py /path/to/project -- opencode run --standalone --auto
python3 ~/.drsg-memory/tools/event-runner.py /path/to/project --minutes 120 -- opencode run --standalone   # 默认一次最多 60 分钟
DRSG_EVENT_LANES=docs python3 ~/.drsg-memory/tools/event-runner.py /path/to/project -- opencode run --standalone
```

## API 错误停住提醒（`stop-failure-notify.py`）

一轮因 API 错误结束（模型不可用、限流、认证失败）之后，会话就停在那里，没有任何东西会唤醒它：Claude Code 会忽略 `StopFailure` hook 的退出码和输出，所以轮询脚本没法让工作继续。`setup.sh` 把这个脚本注册成轮询旁边的第二个普通 `StopFailure` hook（`--no-event-poller` 会把两者一起跳过）。它返回一个 `terminalSequence`：窗口标题改成 `Claude stopped: <项目> (<错误类型>)`，再发一条桌面通知（OSC 9 对应 iTerm2 / Windows Terminal / WezTerm，OSC 777 对应 Ghostty / urxvt / Warp）并响铃。只有交互式会话、并且界面在屏幕上时，Claude Code 才会发出它。

手动试一下——输出就是 Claude Code 会收到的 JSON：

```bash
echo '{"error":"rate_limit","error_details":"429 Too Many Requests"}' \
  | python3 ~/.drsg-memory/tools/stop-failure-notify.py
```

想保留注册、但不出提醒，启动 Claude Code 时设上这个变量：

```bash
DRSG_STOP_FAILURE_NOTIFY_DISABLED=1 claude
```

## 文本化工具调用防护（`textual-tool-call-guard.py`）

`setup.sh` 会将此脚本注册为 `~/.claude/settings.json` 里的全局 `Stop` hook（`--no-textual-tool-call-guard` 可跳过）。当模型把工具调用仅以文本形式输出（如 `<mcp__drsg-events__event_list>{"status":"all"}</mcp__drsg-events__event_list>` 或 `<Bash>{"command":"..."}</Bash>`）而缺少结构化 `tool_use` 块时，钩子通过 `{"decision": "block", "reason": "..."}` 阻止回合结束并要求模型用真正的工具调用重发。

- 此前安装的环境需重跑 `setup.sh` 才会注册到全局。
- 前后带正文解释或多段工具调用时放行，不影响普通对话。
- 要在运行时禁用：

```bash
DRSG_STOP_TEXTUAL_TOOL_CALL_GUARD_DISABLED=1 claude
```

## 审核协助 Stop 守卫（`reviewer-assist-stop-guard.py`）

提醒要求明确的待处理动作，例如 `需要审核方代跑` 或 `I need reviewer help`，不会仅因出现拒绝提示、工具名或脚本解释而触发。代码示例、引用、假设或否定请求、历史或已解决事项，以及仅等待判定，均不触发；逐短句判断，避免旧事项或用户事项掩盖新的审核方请求。这是保守启发式，不是自然语言或权限的完整判定。调用识别只接受精确工具名 `mcp__drsg-events__event_post`、`functions.mcp__drsg-events__event_post`，以及一层 `multi_tool_use.parallel` 的 `tool_uses[].recipient_name`。最近一次真实用户输入后的已识别调用尝试会免除重复提醒，即使尝试失败也一样；这不证明交接成功，更不要求重试被拒调用。`isMeta: true` 元通知和工具结果不重置回合。不查询 Event 状态，关闭 Event 也不永久豁免未来的新请求。

`setup.sh` 始终会将此脚本注册为 `~/.claude/settings.json` 中的同步全局 `Stop` hook；即使关闭已有的可选全局 hook，也仍会注册。只有审核方控制的工作阻塞会话时才会拦截；此 hook 不会自行发送 Event。它只检查当前 transcript 有界的尾部，命中时要求会话发送审核协助 `kind="handoff"` Event，写明阻塞步骤、要求审核方执行的准确动作、当前 tree，以及原始拒绝/错误文本。审核方用 `kind="handoff"` Event 回复，summary 以 `协助完成：` 开头；此请求不授权任何必须由用户决定的事项。没有关闭开关。升级时重新运行 `setup.sh` 安装此 hook，然后重启 Claude Code 会话。

## 敏感文件读取守卫（`sensitive-file-read-guard.py`）

`setup.sh` 会把这个脚本注册成全局 `PreToolUse` 钩子，matcher 是 `Bash|Read|Grep`（`--no-sensitive-read-guard` 可跳过）。它拒绝整段读取可能带凭据的文件（`.mcp.json`、`~/.claude.json`、`.claude/settings*.json`、各类 env（包括 `.drsg/env` 和 `~/.drsg-memory/env`）、`.netrc`、私钥），放行只看结构的读法，例如 `jq '.mcpServers | keys' .mcp.json`、`jq -r '.hooks[][] | .hooks[].command' ~/.claude/settings.json`、`grep -c KEY config.env`，以及 settings 顶层的 `permissions`、`autoMode`、`statusLine` 三块（`jq -r '.permissions.allow[]?' ~/.claude/settings.json`）。解析出错一律放行。完整规则见仓库根目录的 README。

```bash
DRSG_SENSITIVE_READ_GUARD_DISABLED=1 claude
```

## 只运行审过的脚本（`ego-script-guard.py`）

它做什么、怎么让脚本通过审核，见 [README](../README.zh-CN.md#只运行审过的脚本ego-script-guardpy)。`setup.sh` 总会把它注册成全局 `PreToolUse` 钩子，matcher 是 `mcp__.*ego_script_start`，缺了 `--audit` 会报出来。`codex-hook.py`、`agy-hook.py` 和 `dsh-hook.py` 在任何目录里都通过 `hook_run.py` 的 `review()` 询问它。Codex 在 `PreToolUse` 拒绝，在 `PermissionRequest` 放行，因为在它那里，工具运行前答 `allow` 免不掉确认。

它计算 `source` 的 SHA-256，以及 `source` 末尾补一个换行后的 SHA-256，再读本项目带 `scripts_reviewed` 的 Event。只有 `from_path` 是 `~/.drsg-memory/commit-auth.json` 里那个审核方的才算数，开着还是已关闭都一样；由写到这个 sha256 的最新一条决定，同一秒内以撤回为准。记忆服务的地址和 token 只取自 `~/.drsg-memory/env`，因为项目自己的 `.drsg/env` 会话可以改。出错、超时或缺少设置，都按拒绝处理。

```bash
echo '{"tool_name": "mcp__robotgo-ego-script__ego_script_start", "tool_input": {"source": "x"}, "cwd": "'"$PWD"'"}' \
  | python3 ~/.drsg-memory/tools/ego-script-guard.py
```

## 单调用提醒（`single-tool-streak.py`）

`setup.sh` 还会把这个脚本注册成 `~/.claude/settings.json` 里的全局 `PostToolUse` hook（`--no-streak-hint` 可跳过）。每次工具调用后，它读会话 transcript 的末尾；最近三次模型回复都只发了一个调用、而且是 `Read`、`Edit` 或 `Write` 时，往模型上下文里加一句：

```text
最近几轮都只发了一个调用。下一步如果有几处互不依赖的修改或读取，在同一轮里一起发；改完跑测试的那一步照旧单独发。
```

之后某次工具调用成功时，同一个 hook 还会诊断符合条件的失败 `Edit`：报错必须是 `String to replace not found`；把 `old_string` 中每个以 tab 开头的行去掉一个前导 tab 后，必须在当前文件中恰好匹配一次。提示示例（不会附上锚点或文件内容）：

```text
文件 path/to/file 的 Edit 锚点可能多了一个前导 tab：Read 输出中行号后的分隔 tab 不是缩进；每行少一个前导 tab 后重发。
```

同一文件后来已有成功的 `Edit` 或 `Write`、报错不同、匹配次数为零或多次、文件不存在或无法读取时，都不提示。两种提醒都会失败时放行，不会拦截工具调用。要保留 hook 注册、但关闭两种提醒，在启动 Claude Code 前导出：

```bash
export DRSG_SINGLE_TOOL_STREAK_DISABLED=1
claude
```

## 权限护栏（`permission-guard.py`）

可选开启。你不要求就什么都不写：可以经 `setup.sh`（`--permission-guard DIR`、`--reviews-dir DIR`、`--prune-broad`、`--self-commit`），也可以直接运行工具。分两个范围：

- **项目**（`--project DIR`）：只写 `DIR/.claude/settings.local.json`——`DIR/.claude/settings.json` 可能被 git 跟踪，一律不动。它为 `git commit` / `git push` 的各种写法（`git`、`rtk git`、`/usr/bin/git`；不带参数、带 `-C DIR`、带 `-c k=v`）以及 `gh pr create` 加上 `ask` 规则。ask 规则优先于 allow 规则，所以文件里已有的 `Bash(rtk git *)` 这类宽规则再也不能不问就 commit 或 push。它还为只读 git、modern-go 指引脚本和四个验证工具（`affected-tests.py`、`completeness-guard.py`、`check-docs.py`、`check-no-machine-paths.py`）加上窄 `allow` 规则：工具目录里的副本（绝对路径和 `~/` 两种写法），以及项目自己 `tools/` 下有的副本（相对路径和绝对路径），都按 `python3 <路径>` 放行；auto 模式保留窄规则，并且不调用分类器就能放行。仓库里的副本被会话改过之后照样放行，不和 git 里的版本比对。升级 kit 之后重跑 `apply --project DIR` 才会加上新规则。`Bash(python3 *)` 这类宽解释器规则——auto 模式会丢弃它，其他模式下等于放行一切——只报告；加 `--prune-broad` 才删除。加 `--self-commit` 时不写 `git commit` 的 ask 规则，本工具以前写过的会删掉（你自己写的保留）；`git push` 和 `gh pr create` 照旧要问，`check --self-commit` 会把残留的 commit ask 规则报成漂移。除此之外什么都不删。
- **用户**（`--user --reviews-dir DIR`）：写 `~/.claude/settings.json`（或 `$CLAUDE_CONFIG_DIR/settings.json`）里的 `autoMode`，这是 Claude Code 读取它的唯一位置。三条自然语言规则告诉 auto 模式分类器：DIR 下的脚本，在 agent 用 Write 把一份原样副本写到 `/tmp` 之后可以运行——分类器看的是工具输入、看不到工具输出，所以 `cat` 不算——并且可以往那里写回执文件。每条以 `(drsg-harness-kit permission-guard)` 开头；手写的同内容规则会被替换，其他条目保留。`--self-commit` 再加第四条：在当前分支上把本会话改过的文件提交到本地、不改写已 push 的历史、不用 `--no-verify`，可以不问；push、tag、发版和 PR 一律不在其中。不带这个选项重跑 `apply --user` 会保留它，加 `--no-self-commit` 才去掉。

```bash
# 项目范围；重复运行不会重复添加
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --prune-broad
python3 ~/.drsg-memory/tools/permission-guard.py check --project /path/to/project   # 有漂移时退出码 1
python3 ~/.drsg-memory/tools/permission-guard.py remove --project /path/to/project
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --self-commit
python3 ~/.drsg-memory/tools/permission-guard.py check --project /path/to/project --self-commit
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --no-self-commit

# 用户范围
python3 ~/.drsg-memory/tools/permission-guard.py apply --user --reviews-dir /path/to/workspace/reviews
python3 ~/.drsg-memory/tools/permission-guard.py check --user --reviews-dir /path/to/workspace/reviews
python3 ~/.drsg-memory/tools/permission-guard.py remove --user
python3 ~/.drsg-memory/tools/permission-guard.py apply --user --reviews-dir /path/to/workspace/reviews --self-commit

# event.py 不在 ~/.drsg-memory/tools 时
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --tools-dir /opt/drsg/tools
```

只有你的全局 `CLAUDE.md` 允许「没经过审核的改动不问就提交」时才用 `--self-commit`：这些规则只是不再弹框，模型照样按你的指令办事。要切换所有已安装的项目，对每个项目目录各跑一次项目范围的 `apply --self-commit`。

`--self-commit` 和 `--no-self-commit` 都不给时，`apply` 和 `check` 沿用现有状态：项目里已经有本工具的 push ask 规则、却没有它的 commit ask 规则，就保持 `--self-commit` 状态；用户 `autoMode` 里已经有本地提交那一条，就保留它；这时 `apply` 会打印 `keeping --self-commit`。本工具从没碰过的新项目照样写入 commit ask 规则。要回到逐次询问，加 `--no-self-commit`。

规则对之后新开的会话生效。`claude auto-mode config` 会显示分类器将读取的用户范围条目。

用户范围的规则只允许分类器把 DIR 下的其他文件当数据读。计划里如果让脚本把 DIR 里的文件拷进仓库再执行（比如新的测试脚本），会被当成外部代码拦下。这类文件要让执行方自己用 Write 写进仓库，计划里的脚本只核对它（用 `cmp` 比内容，再看可执行位）。

## 共享记忆库备份

在线备份会导出全部 plane，过程中 DrSG daemon 保持运行。工具从 `~/.drsg-memory/env` 读取 `DRSG_TOKEN` 和 `DRSG_API`；凭据不会放入命令行参数。

```bash
python3 ~/.drsg-memory/tools/memory-backup.py backup --keep 7
python3 ~/.drsg-memory/tools/memory-backup.py drill
```

备份保存在 `~/.drsg-memory/backups`。`--keep N` 配置保留份数，默认 7。演练会把最新备份恢复到一次性临时库、核对后删除；不会打开生产库。

### SessionStart 健康提示

如果已配置的记忆 daemon 不可达，SessionStart 会在终端显示提示：本会话没有 briefing、Event 或召回；daemon 恢复前，本会话看到的 Event 列表也不可信。终端中的默认提示如下（英文原文）：

```text
⚠ DrSG memory daemon is unreachable. This session has no briefing, Events, or recall. Restore it with: ~/.drsg-memory/tools/serve.sh start
```

运行以下命令启动 daemon：

```bash
~/.drsg-memory/tools/serve.sh start
```

daemon 提示会在启动、恢复会话和 compact 时显示。如果设置了 `DRSG_MEM_DIR`，命令会改用该目录，而不是 `~/.drsg-memory`。

只有新会话启动时，且 daemon 可达、`DRSG_API` 指向本机回环地址，hook 才会检查本地备份目录。如果没有有效备份，或最新有效备份超过年龄阈值，终端会显示以下英文提示（原文）：

```text
⚠ DrSG memory backup: no valid backup found. Run: python3 ~/.drsg-memory/tools/memory-backup.py backup; then python3 ~/.drsg-memory/tools/memory-backup.py drill
⚠ DrSG memory backup: latest valid backup is 10 days ago. Run: python3 ~/.drsg-memory/tools/memory-backup.py backup; then python3 ~/.drsg-memory/tools/memory-backup.py drill
```

要消除备份提示，请手动依次运行：

```bash
python3 ~/.drsg-memory/tools/memory-backup.py backup
python3 ~/.drsg-memory/tools/memory-backup.py drill
```

`DRSG_BACKUP_MAX_AGE_DAYS` 设置年龄阈值（默认 `7` 天）；设为 `0` 可关闭备份检查。值无效时回退为 `7`。请在 Claude Code 继承的环境中设置，例如 `export DRSG_BACKUP_MAX_AGE_DAYS=14`。如果设置了 `DRSG_MEM_DIR`，把命令里的默认 `~/.drsg-memory/tools/...` 替换为 `$DRSG_MEM_DIR/tools/...`。Hook 只检查并提示，不会自动启动 daemon，也不会替你运行 backup 或 drill。

恢复前先停止 daemon；这会断开所有活跃 MCP 会话。将旧的 `memory.drsg` 目录及 `memory.drsg.bm25` / `memory.drsg.hnsw` sidecar 移到别处。恢复命令不会覆盖已有目标；`DRSG_API` 上还有东西在应答时，也会以 `daemon still running` 拒绝——没停的 daemon 会继续往你挪走的目录里写，这些写入会丢：

```bash
python3 ~/.drsg-memory/tools/memory-backup.py restore --latest
~/.drsg-memory/tools/serve.sh start
```

下面的 `--from` 示例用于选择较早的备份：

```bash
python3 ~/.drsg-memory/tools/memory-backup.py restore --from /path/to/backup-directory
```恢复时会重新核对 manifest 和文件哈希、重新映射节点 ID 并保持边端点连通；发布前会核对各 plane 的数量、属性和索引声明。BM25/HNSW sidecar 是可重建缓存；数据和索引声明会恢复，DrSG 打开库时会重建缓存。

`setup.sh` 不会安装任何定时任务。建议在升级 DrSG 之前或进行大批迁移之前，手动运行一次 `backup`，再运行一次 `drill`。

冷备是在线备份之外的另一条路径；停止 daemon 会断开所有活跃会话：

```bash
DB="$HOME/.drsg-memory/memory.drsg"
SNAPSHOT="$HOME/.drsg-memory/cold-$(date -u +%Y%m%dT%H%M%SZ).drsgsnap"
"$HOME/.drsg-memory/tools/serve.sh" stop
"$HOME/.drsg-memory/bin/drsg" --db "$DB" snapshot "$SNAPSHOT"
"$HOME/.drsg-memory/tools/serve.sh" start
```

备份和库在同一块盘上：它防的是逻辑损坏，防不了这块盘坏掉。请定期把最新一份备份拷到别的盘：

```bash
cp -a "$(ls -d ~/.drsg-memory/backups/backup-* | tail -1)" /path/on/another/disk/
```

## 运维清单

单机安装保持健康要做的事：

| 什么时候 | 命令 | 正常结果 |
|---|---|---|
| 每天；升级或大批迁移之前 | `python3 ~/.drsg-memory/tools/memory-backup.py backup --keep 7` | `backup created` |
| 每周 | `python3 ~/.drsg-memory/tools/memory-backup.py drill` | `drill passed` |
| 每周 | 把最新备份拷到别的盘（命令见上） | 拷贝存在 |
| 每次升级 kit 之后 | `python3 ~/.drsg-memory/tools/audit_deployment.py --all` | `Audit Result: PASSED` |
| 会话提示 daemon 不可达 | `~/.drsg-memory/tools/serve.sh status`，再 `~/.drsg-memory/tools/serve.sh start` | `running (pid …)` |

升级：先 `backup`、`drill`，再运行新 bundle 的 `setup.sh` 和 `setup.sh --all-projects --bin <drsg 路径>`，重启 Claude Code 会话，最后跑一次审计。回滚用上一版的 bundle 按同样步骤做；只有库本身损坏时才需要从备份恢复。

查看不属于例行的 daemon 警告（幂等创建产生的 `already exists`、`conflict: external key` 已滤掉）：

```bash
grep WARN ~/.drsg-memory/logs/drsg.log.$(date -u +%F) \
  | grep -v -e 'already exists' -e 'conflict: external key'
```

出现 `unauthorized` 说明有客户端发了 daemon 不认的 token：对照各项目的 `.drsg/env` 和 `~/.drsg-memory/env`，再找有没有测试或脚本在连默认地址。

## 说明

- **LLM key 永远不会离开 server。** 传给 `digest.run` 的是环境变量的*名称*；daemon 从自己的进程环境读取值。项目的 `.drsg/env` 只保存名称，不保存值。
- **L3 是可选且异步的。** 设置 `--l3-chat` 后，`session_end` 会 detach 地启动提炼，因此结束会话不会等待 LLM 调用。失败会写入项目的 `.drsg/l3.log`。
- **Hook 会被覆盖，而不是合并。** 如果项目已有自己的 SessionStart hook，它会丢失。请先备份。
- **每个项目一份配置。** 每个 `.drsg/env` 都是独立的：不同项目可以使用不同的 L3 设置，也可以指向不同的 daemon。

## 通用交付闭环守卫（`completeness-guard.py`）

为所有接入项目提供的通用交付防遗漏守卫。
检查 git diff 中新增的对外可见名字（CLI 选项、环境变量、HTTP 路由、配置键），
并确保它们在项目文档中已有记录。

已有目录不在 Git 仓库内时，在读取配置、检查 diff 之前跳过，退出 0，只打印一行
`WARN`。加 `--json` 时，警告放在原有 JSON 对象的 `advisories` 中，stdout 仍是合法 JSON。
其他仓库探测错误（包括 Git 不存在、路径不可访问）保留 stderr 诊断并退出 1，不能当成成功跳过。
仓库内子目录和 `.git` 文件形式照常支持。例如在 tools 目录运行
`python3 completeness-guard.py --repo /tmp --json`；当 `/tmp` 不在仓库内时，
应看到跳过结果，不再喷出多条 Git 报错。

```bash
python3 completeness-guard.py                         # 检查当前工作区
python3 completeness-guard.py --staged                 # 检查暂存区（用于 pre-commit）
python3 completeness-guard.py --repo /path/to/project --base origin/main
python3 completeness-guard.py --json                  # 结构化输出
```

项目可通过根目录 `.completeness.json`（或 `.drsg/completeness.json`）声明配置，
将提示级发现提升为阻断提交的 pre-commit 错误。

它看哪些文件：名字只从 `.sh`、`.bash`、`.yml`、`.yaml`、`.py`、`.go` 和没有扩展名的脚本里抽，测试文件（`tests/`、`*_test.go`、`test_*.py` 等）一律不看；shell 的选项只认 `case` 分支标签。没写 `docs` 列表时，搜 `README*`、`*/README*.md` 和 `docs/**/*.md`。

## 常驻 Agent 规则体积门（`check-docs.py`）

`check-docs.py` 的 `AE1` 检查常驻文件 `claude/AGENT-EFFICIENCY.md`，估算上限为 3,500 tokens。从 `tools/` 目录运行下面的命令，可显示当前估算值和检查结果：

```bash
python3 check-docs.py
```

## 受影响的测试（`affected-tests.py`）

按工作区的改动选出它能影响到的测试，回归时不必每次跑整包。它读 `git diff <base>` 和未跟踪的文件，打印要跑的命令：

```bash
python3 ~/.drsg-memory/tools/affected-tests.py                     # 工作区对比 HEAD
python3 ~/.drsg-memory/tools/affected-tests.py --base <tree 或提交> --run
python3 ~/.drsg-memory/tools/affected-tests.py --repo /path/to/project --json
python3 ~/.drsg-memory/tools/affected-tests.py --config /tmp/at.json --graph-repo my-repo
```

怎么选：

- **Go**：按包选，依据是 `go list -test`。依赖里含有改动包的测试都会跑。包目录里的非 Go 文件（testdata、`//go:embed`）算作这个包的改动。被构建标签排除的文件列为 ignored。
- **Rust**：按 crate 选，依据是 `cargo metadata --no-deps --offline`。改动文件归属的 crate，以及所有通过 path 依赖它的 crate 都会选中，依赖关系也会跨 workspace 计算；`Cargo.lock` 和 workspace 根 manifest 改动会选中对应 workspace 的成员。
- **Python**：在仓库的代码图里，沿记录的 `CALLS` 边（最多 6 跳）能走到改动函数或类的测试函数；再加上文本里提到改动符号或模块名的测试文件。函数之外的改动（常量、import）算作这个模块里每个函数都改了。代码图经 `codegraph-router.py` 查询，仓库要先用 `codegraph.sh install` 注册；worktree 用 `--graph-repo <主检出的名字>`。
- **Shell**（只在配置了时启用）：先把 import 了改动模块的 Python 模块也算进来，再选文本里提到这些文件的测试脚本。

遇到它判断不了的改动，它回答 `mode: full` 并给出理由、退出码 3，绝不缩小选择：依赖清单或 `conftest.py` 改了、没有规则覆盖的文件、代码图连不上、某个符号在起点存在但图里没有（图过期）、图里没有这个文件的定义、改了代码却选不出任何测试。加 `--run` 时，这种情况会跑配置里的 `full` 命令。不加 `--run` 时，有选择退出 0，要整包退出 3，用法或 git 出错退出 2；加 `--run` 时有命令失败退出 1。

输出每项一行：`mode:`（`selected`、`full` 或 `none`）、`full:` 理由、`ignored:` 路径、`run:` 命令，以及 `why:`（每个测试是因为什么被选中）。验收请求里把全部输出贴上，审核方按 `why:` 核对选择。

每个仓库的设置写在仓库根目录的 `affected-tests.json`（键都可省略；`--config` 可以指向别处）。根目录文件不存在时，仍会读取旧位置 `.drsg/affected-tests.json`。两处文件同时存在时，工具以退出码 2 报错并列出两个路径；删除其中一个即可消除歧义。

```json
{
  "full": "bash tests/test-all.sh",
  "always": ["make lint"],
  "full_triggers": ["tests/lib/*"],
  "ignore": ["frontend/*", "deploy/*"],
  "go": {"tags": "unit"},
  "rust": {"args": "--all-features", "exclude": ["plugins/*/component"]},
  "python": {"runner": ".venv/bin/python -m pytest"},
  "shell": {
    "tests": "tests/*.sh",
    "exclude": ["tests/test-all.sh"],
    "runner": "bash",
    "path_map": {
      "tools/templates/settings-hooks.json": ["tests/setup-reuse-token.sh"]
    }
  }
}
```

`shell.path_map` 按精确的仓库相对路径映射到 shell 测试脚本。每个目标必须匹配 `shell.tests`、不能被排除且必须存在；映射无效时按配置错误处理。映射会选择对应脚本并输出 `why:`，但不会覆盖整包触发条件。`rust.args` 会在选中的 `-p` crate 参数前追加 Cargo 选项；`rust.exclude` 是匹配相对仓库目录的 crate 路径 glob 列表。`always` 里的命令每次选择都先跑；`full_triggers` 追加会强制整包的路径；`ignore` 里的路径不归这个工具管（仍然打印成 `ignored:`）。第一次运行报出很多 `full: no rule covers …`，而这些文件没有单元测试会读（部署文件、CI 配置），就把它们加进 `ignore`。

代码图是下界：解析不了的调用不会成为边。文本匹配补上了大部分缺口，发版前（`release.sh check`）照旧跑整包。`DRSG_AFFECTED_ROUTER` 让工具改用另一个路由模块，契约测试用它接一个桩代码图。

## 敏感字面量提交守卫（`forbidden-literals-guard.py`）

检查暂存区、提交信息或全部 git 历史中的敏感标识。违规时仅报告 `文件:行号 matches #序号`，绝不回显字面量本身。二进制文件自动跳过。

```bash
python3 forbidden-literals-guard.py --staged
python3 forbidden-literals-guard.py --commit-msg /path/to/COMMIT_EDITMSG
python3 forbidden-literals-guard.py --history
python3 forbidden-literals-guard.py --repo /path/to/project --list /path/to/list
```

- 名单默认位于 `<项目>/.drsg/forbidden-literals`；
- 名单必须被 git 忽略且未被跟踪，否则退出码 3 拒绝运行；
- 退出码：0 通过或已禁用，1 检出违规字面量，3 配置或安全错误。`re:` 规则写错或为空都算配置错误：这时什么都不检查，报错指向名单的那一行，而不是把要提交的每一行都报成违规：

  ```text
  ERROR: forbidden-literals list /path/to/project/.drsg/forbidden-literals has 1 invalid rule(s); nothing was checked. Fix the list:
    line 3: empty regex (it would match every line)
  ```

- 项目级关闭：`git config --local drsg.forbiddenLiterals false`。


## Event 正文接力原生通道验收（todo-52 A1）

这是需显式开启的开发验收夹具：用本地假 API 测试已安装的 CLI，不调用模型。
要求 Linux、Python 3，以及调查时 SHA-256 为
`b73676430af12f97316a798b8371f81d640f90a58bdcb8f3ce56a835bb47df56`
的 CLI。二进制不同时记 NOT_RUN，不算已修复，也不要为跑测试而升级或替换它。

```bash
RUN_EVENT_WAKE_RELAY_NATIVE=1 bash tests/event-wake-relay-native.sh
python3 -I tests/event-wake-relay-native-mutations.py
```

检查实际请求正文中的三种情况：异步空唤醒基线、`stop_hook_active=true`
的同步 Stop 接力、PostToolUse additionalContext 接力。这里的 helper 是合成桩；
通过不代表正式接力的 owner 校验、持久化、去重和故障恢复已实现或验收。
不设置开关时 shell 入口明确输出 SKIP，没有取得原生证据。测试使用临时
HOME/config/cwd 和不转发的本地 API，不继承真实凭据，不改 CLI 或真实配置；
这不等于操作系统级网络沙箱。合成夹具目录留在临时目录供核查。

自检控制：下面两条分别预期退出 1 和 2，不能当成变异全部杀死。

```bash
python3 -I tests/event-wake-relay-native-mutations.py --control survivor
python3 -I tests/event-wake-relay-native-mutations.py --control broken
```

### 可靠回执与重复错误停止

回执、送审和普通判定优先使用 MCP `event_reply`，只传本项目收到的原单 key
和回复内容；收件方从原单推导。它不关闭原单，也不取代其他单，处理完后按流程
单独 `event_done`。结构化提交授权仍须 `commit_auth_post`，不能用普通回复替代。

```json
{"event_key":"evt-incoming","summary":"请求验收：合成改动","kind":"handoff","ref":"reviews/change.md"}
```

独立新工作仍用 `event_post`：

```json
{"recipient":"/path/to/other-repo","summary":"实施已确认的改动","kind":"handoff"}
```

显式替代使用 MCP `event_post`：

```json
{"recipient":"/path/to/other-repo","summary":"替代我此前的开放请求","kind":"handoff","supersedes":"evt-my-open-request"}
```

只有明确替换自己的旧单才在 `event_post` 传 `supersedes`；目标须是自己发给同一
收件方、仍开放的单，不能填正在回复的入站单。未提交代码的回复引用 diff/tree
文档，不编造尚未入图的符号，也不为建图提前提交。

参数拒绝返回 `EVENT_POST_ERROR` JSON：`posted=false`、错误字段与安全修正提示。
`EVENT_POST_STATUS` 区分新单已投递但旧单未关（`posted=true`）、同一秒内已发过一条完全相同的
Event（`posted=true`，`error_type` 为 `AlreadyPosted`，`key` 是那一条）和结果不确定
（`posted="unknown"`）；两者都不能盲目重发，同一提示内同一路由链的再次发送
也会停止，即使删掉supersedes也不重投。只读event_list不受影响，核实后由新用户提示恢复。

部署后，`event_retry_guard.py` 从 `PostToolUseFailure` 只记错误字段的指纹；
同一会话、同一提示中再次提交相同错误时，`PreToolUse` 同时拒绝执行并停止模型
循环。应改正该字段或请求协助；仅改摘要不能消除同一个错引用。新用户提示和
新会话隔离。状态最多128个会话、每会话32条指纹和8 KiB，24小时过期；缺身份、
状态不可写或锁不可用时明确提示保护不可用，不冒充已生效。不保存原始摘要、ref、
凭据或会话ID。需要新版MCP及钩子注册，代码落库不等于已部署；部署、重启另行授权。
