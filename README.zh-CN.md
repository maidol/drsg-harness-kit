# drsg-harness-kit

DrSG 的智能体侧工具集，集中在一个仓库中：为 Claude Code 提供共享的长期记忆层（hooks、daemon 和跨项目待办），为每个仓库提供代码图及将多个代码图置于一个 MCP 入口后的路由器，同时提供在没有这些组件的机器上完成安装的脚本。

[English](README.md)

**仅支持 Linux。** daemon 控制器通过 `/proc/<pid>/fd` 查找持有数据库 LOCK 的进程，以此识别正在运行的 daemon；其他平台没有等价机制。因此 `install-drsg.sh` 会拒绝其他平台，而不是安装一个之后才会失败的二进制。`setup.sh` 会写入 `$HOME`，运行前请先阅读脚本。

## 目录结构

| 路径 | 用途 |
|---|---|
| `tools/` | 所有实际运行的内容。该目录会被安装到 `~/.drsg-memory/tools/`。 |
| `tools/templates/hooks/` | 四个 Claude Code hook，由 `tools/install.sh` 复制到各个项目。 |
| `skills/codegraph/` | 代码图运维 skill，安装到 `~/.claude/skills/`。 |
| `skills/agent-efficiency-retro/` | 会话效率复盘 skill：统计工具调用、一轮多调用比例、单轮耗时随上下文的变化，Claude Code 和 Codex 的会话都能看，安装到 `~/.claude/skills/`。 |
| `skills/diagram-conventions/` | 出图约定 skill：按句子里的连接词选架构图/流程图/时序图，安装到 `~/.claude/skills/`。第三方的 `archify` 不归本仓库分发，它指向本 skill 的那段是手工追加在其 SKILL.md 末尾的 `<!-- local: diagram-conventions -->`，重装 archify 后要补回。 |
| `claude/AGENT-EFFICIENCY.md` | Agent 执行效率规则，复制到 `~/.claude/` 并由全局 CLAUDE.md 用 `@` 引入（setup 第 2 步）。 |
| `claude/CROSS-PROJECT-REVIEW.md` | 跨项目审核完整规则，供审核方和双重角色会话读取；复制到 `~/.claude/`，但**不用** `@` 引入（setup 第 2 步）。 |
| `claude/CROSS-PROJECT-EXECUTION.md` | 执行方处理 handoff、设计/计划评审、验收和协助的短规则；复制到 `~/.claude/`，但**不用** `@` 引入（setup 第 2 步）。 |
| `claude/CROSS-PROJECT-COMMIT.md` | 执行方处理提交授权的短规则；复制到 `~/.claude/`，但**不用** `@` 引入（setup 第 2 步）。 |
| `claude/MAIN-BRANCH-WORKFLOW.md` | 用户级主工作区/当前分支工作流规则，默认安装，可独立开关。 |
| `docs/{en,zh}/src/` | 使用指南，包含五张图。 |
| `setup.sh` | 在新机器上安装；从解包后的 bundle 中运行。 |
| `remote-setup.sh` | 一条命令把另一台机器配好，由这台机器上的审核方审核。 |
| `pack.sh` | 构建 bundle。 |
| `release.sh` | 检查、打包并发布版本。 |
| `install-drsg.sh` | 机器没有 `drsg` 时下载其二进制。 |
| `tools/codegraph-router-setup.sh` | hub 项目的可选 router MCP 配置。 |
| `tools/codegraph-usage-setup.sh` | 可选的 native/routed usage-report Stop hook。 |

## 发布（维护者）

先运行 `check`，再编写发布说明。`publish` 会 push 并公开发布 GitHub Release；只有在用户明确授权后才能运行。

```bash
./release.sh check v1.7.1 --tested-tree <tree>
./release.sh publish v1.7.1 --notes <notes 文件>
```

## 安装

在尚未安装这些组件的机器上：

```bash
./pack.sh                                   # 写入 dist/drsg-harness-kit-<ver>.tar.gz
tar xzf dist/drsg-harness-kit-*.tar.gz -C /tmp
/tmp/drsg-harness-kit-*/setup.sh --project /path/to/project --repo /path/to/repo
```

如果安装包是从 Release 下载的，先在放着这两个文件的目录里校验（v1.19.0 之后的版本）：

```bash
sha256sum -c drsg-harness-kit-*.tar.gz.sha256
```

对已安装项目重新运行 setup 时，安装器会在进程内部复用项目 `.drsg/env` 中的凭据：不打印 token、不将其放入命令行。`drsg-events` MCP 条目会刷新；已有 `drsg` 条目会保留。若 `drsg` 注册缺失，setup 会把它直接写进 `~/.claude.json`（设了 `CLAUDE_CONFIG_DIR` 时是 `$CLAUDE_CONFIG_DIR/.claude.json`），token 不进命令行、不进输出。新项目加入正在运行的 daemon 时不必传 `--token`：setup 读取 daemon 自己保存在 `~/.drsg-memory/env` 里的 token，先经 daemon 验证通过才使用。那个文件不存在、或者属于另一个 daemon 时，仍需 `--token <t>`；安装器不会自行生成替代 token，因为这会使已写入的客户端配置失效。`install.sh --audit` 会报告 `drsg` 条目缺失、或条目里的 token 和项目 `.drsg/env` 不一致的项目（只比哈希，不打印）。

```bash
./setup.sh --project /path/to/new-project   # 加入运行中的 daemon，不需要 --token
```

`--project` 还会在该项目里装一个 git pre-commit hook，运行 `completeness-guard.py --staged`：新增的命令行选项、环境变量、路由或配置键在文档里找不到时打印提示；只有项目声明了 `.completeness.json` 才会拦下提交。项目已有自己的 pre-commit hook、或者设了 `core.hooksPath` 时不动它，安装器会打印手动串联的那一行。用法和声明文件见 [tools/README.zh-CN.md](tools/README.zh-CN.md#通用交付闭环守卫completeness-guardpy)。

`setup.sh` 默认把 `claude/MAIN-BRANCH-WORKFLOW.md` 安装为用户级指令，且独立于 skills 安装选项。“主分支”指主工作区当前检出的分支，不一定名为 `main`；该规则不会切换分支，也不是强制执行的沙箱。可用 `--no-main-branch-workflow` 独立关闭，或运行下列工具切换。关闭状态记录在 `$CLAUDE_CONFIG_DIR/.main-branch-workflow.disabled`（通常是 `~/.claude/.main-branch-workflow.disabled`）；`status` 会报告当前状态。若全局文件中有手写的重复规则，它仍归用户所有；若不再需要，请由用户自行删除。当前分支不是默认分支时，规则要求每个会话第一次提交前问一次；收到审核方「验收通过并授权提交」的 handoff、且目标分支等于当前分支时，授权就算这次确认，执行方直接提交。

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-main-branch-workflow  # 安装时关闭
~/.drsg-memory/tools/main-branch-workflow-config.sh status
~/.drsg-memory/tools/main-branch-workflow-config.sh disable
~/.drsg-memory/tools/main-branch-workflow-config.sh enable
```

重新连接时，`claude -c` 会继续当前目录中最近的会话，不接收会话 ID；按 ID 恢复请用 `claude -r <session-id>`。如果会话在 worktree 中，`/exit` 会返回主工作区，但不会终止 Claude Code。若原进程仍在运行，优先使用 `tmux attach` 回到该进程。

## Agent 执行效率规则

`claude/AGENT-EFFICIENCY.md` 是常驻层，放高风险规则，估算上限为 3,500 tokens。`setup.sh` 会把它和两份按需文件复制到 `~/.claude/`；全局 `CLAUDE.md` 只引入常驻文件。

- 测试命令或结果出现时，或 Edit/MultiEdit 报锚点不匹配、无变化时，读取 `~/.claude/AGENT-EFFICIENCY-TESTING.md`。
- 命令报告 ENOSPC、准备对生产/外部服务写入、或要处理可能含凭据的文件时，读取 `~/.claude/AGENT-EFFICIENCY-OPERATIONS.md`。
- 只有用户配置了审核方或当前任务指定审核方，才启用跨项目流程；否则不要猜审核方。
- 处理 handoff、设计/计划评审、验收协作或请求协助：只读 `~/.claude/CROSS-PROJECT-EXECUTION.md`。
- 收到提交授权并准备提交：只读 `~/.claude/CROSS-PROJECT-COMMIT.md`。
- 承担审核方角色或双重角色：读 `~/.claude/CROSS-PROJECT-REVIEW.md` 完整版，不读两份短文件。

新增规则时，始终需要且失手代价高的行为留在常驻层；其余细则按可观察的触发条件放进对应按需文件。安装和机制说明写在本 README，不代替 agent 规则。

## 压缩交接

本节讲的是 Claude Code；[Codex](#codex可选按项目开启) 的交接存在同一个地方，不同之处写在那一节。

项目安装会在 `CLAUDE.md` 中加入 kit 管理的 `# Compact instructions` 区块，要求压缩摘要单列结构化的「交接」章节，记录计划、当前步骤、下一步、未解决报错、用户原话约束和未提交文件。重复安装会幂等刷新这一区块，文件其余部分仍归项目所有。若 `CLAUDE.md` 已被 Git 跟踪，安装时会提示该区块会出现在 `git diff` 中，供你自行决定是否提交。

使用 1M 上下文时，可在 `.claude/settings.local.json` 的 `env` 中把自动压缩窗口设为 300k：

```json
{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"300000"}}
```

请填纯数字：`300k` 会被读成 100k，而不是 300k。上下文越长，每轮仍会变慢；缓存只省钱，不省时间。`/clear` 是用户主动触发的新会话边界；SessionStart 会在 `clear` 时注入符合条件的待处理交接，并在 hook 成功输出后标记为已消费。

项目 PreCompact hook 在每次手动或自动压缩前输出这一区块（读自磁盘上当前的 `CLAUDE.md`，去掉别名注释），Claude Code 会把它作为 `Additional Instructions` 附在压缩提示词末尾。没有它时，长会话的摘要常常漏掉「交接」，续接的会话也只能看到上次压缩时保存的旧版 `CLAUDE.md`。项目没有该区块或设置了 `DRSG_COMPACT_HANDOFF=0` 时不输出任何内容。`/compact` 之后 Claude Code 会在界面上回显这段文字。

项目 PostCompact hook 会把手动或自动压缩传入的 `compact_summary` 脱敏后保存在项目目录之外；它不读取 transcript 正文，也不调用模型。记录按项目真实路径的 SHA-256 分目录，默认位于 `${XDG_DATA_HOME:-$HOME/.local/share}/drsg/compact-handoffs/<真实路径的sha256>/`，目录权限为 `0700`、文件权限为 `0600`。默认保留 72 小时、最多 10 条；`DRSG_COMPACT_HANDOFF_TTL_HOURS` 可调整时限。SessionStart 只在 `startup` 和 `clear` 注入未消费交接，并且仅在 hook 成功输出后标记为已消费。注入时优先放「交接」章节，附完整记录路径，文本最多 8,000 字符。transcript 只检查修改时间，用于提示压缩后是否继续工作，不读其内容。即使记忆 daemon 不可用，本地交接仍可工作。在 Claude Code 的环境中设置 `DRSG_COMPACT_HANDOFF=0` 可同时关闭保存与注入。

记录会保存 Claude 进程 PID、`/proc` 启动时间和排序后的车道列表。`startup`/`clear` 优先使用同一进程身份的记录；没有时，才可接管所有车道列表完全相同且已退出的记录。其他仍活跃的 owner 只显示计数；其他车道的已退出记录只列出元数据、不注入摘要。`claude -r` 通过原 `session_id` 恢复：SessionStart 成功输出后消费对应记录，但不注入正文。同一 session 再次压缩会覆盖旧记录。72 小时 TTL 对所有记录生效；10 条上限清理会保护活跃 owner，如果全部记录都活跃，数量可能暂时超过上限。

Linux 上可只列出 owner 元数据，不打印摘要或 Event 字段：

```bash
python3 - <<'PY'
import glob
import hashlib
import json
import os
import pathlib

project = os.path.realpath(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
base = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
key = hashlib.sha256(project.encode()).hexdigest()
for path in sorted(glob.glob(os.path.join(base, "drsg", "compact-handoffs", key, "*.json"))):
    try:
        record = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
        owner = record.get("owner") if isinstance(record.get("owner"), dict) else {}
        pid, start = owner.get("pid"), owner.get("start")
        lanes = owner.get("lanes") if isinstance(owner.get("lanes"), list) else ["*"]
        status = "unknown"
        if isinstance(pid, int) and isinstance(start, int):
            try:
                rest = pathlib.Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split()
                status = ("exited" if int(rest[19]) != start or rest[0] in ("Z", "X") else "active")
            except (OSError, ValueError, IndexError):
                status = "unknown"
        lanes = [lane for lane in lanes if isinstance(lane, str)]
        print("%s\t%s\t%s\t%s\t%s\t%s" % (
            pid if pid is not None else "?", status, ",".join(lanes),
            record.get("created_at", "?"), bool(record.get("consumed")), path))
    except (OSError, ValueError):
        continue
PY
```

查看某个项目的记录目录：

```bash
PROJECT="$(realpath /path/to/project)"
KEY="$(printf %s "$PROJECT" | sha256sum | cut -d' ' -f1)"
ls -la "${XDG_DATA_HOME:-$HOME/.local/share}/drsg/compact-handoffs/$KEY"
```

PostCompact 只核对模板字段是否有非空值，不会改写摘要。缺字段或缺少「交接」章节时，下一次 startup/clear 注入会显示提醒；字段齐全时不增加文字。旧记录、未托管项目和核对失败均视为未核对，不显示缺项提醒。若只想查看某条记录的字段名和在场状态、不打印摘要或字段值，可运行：

```bash
python3 - /path/to/one-record.json <<'PY'
import json
import pathlib
import sys

record = json.loads(pathlib.Path(sys.argv[1]).read_text())
check = record.get("handoff_check")
if not check:
    print("未核对")
else:
    for field in check.get("fields", []):
        state = "在场" if field.get("present") else "缺失"
        print(f"{field['name']}\t{state}")
PY
```

可单独为某个项目关闭或恢复托管指令，不必运行整套安装。退出标记按项目真实路径计算，保存在 `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/compact-instructions-opt-outs/`；项目处于退出状态时，安装与审计都不会读取或改动其 `CLAUDE.md`：

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-compact-instructions /path/to/project  # 关闭
/tmp/drsg-harness-kit-*/setup.sh --compact-instructions /path/to/project     # 恢复
```

`/clear` 仍会清除当前对话的活动上下文；交接是在后续 startup 中恢复工作的独立路径，不会原样保留已清除的上下文。依赖该流程前，应在交互式会话中手动验证 `/compact` 和 `/clear`。自动压缩及其 PostCompact payload 也应在实际使用的 Claude Code 版本上核实；不能仅凭会话变长就认定自动压缩已触发。


## Superpowers 文档归档

`~/.drsg-memory/commit-auth.json` 配置了审核方仓库时（或 `DRSG_MEM_DIR` 指向其他 memory 目录时），setup 会让新产生的 Superpowers 文档——设计、实施计划、评审与验收记录——保存到审核方仓库的 `reviews/<项目>/docs/superpowers/`：在项目 `CLAUDE.md` 写入独立托管区块，并只把这一个目录加进 `.claude/settings.local.json` 的 `permissions.additionalDirectories`。没有审核方配置时不写归档规则；已有文档不迁移。若已知项目有同名目录，会 fail closed；请重命名其中一个项目目录。`setup.sh --all-projects` 用项目清单检查重名；不得不退回 registry 查询时会显示警告。

```bash
/tmp/drsg-harness-kit-*/setup.sh --project /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --no-superpowers-docs /path/to/project  # 关闭
/tmp/drsg-harness-kit-*/setup.sh --superpowers-docs /path/to/project     # 恢复
/tmp/drsg-harness-kit-*/setup.sh --all-projects
```

关闭时只删除托管区块和有归属记录证明由 kit 添加的 allow；已归档文件保留。项目级 `PreToolUse` 写入守卫始终注册，开启、退出、审核方自身项目都不改变该 Hook。`install.sh --audit` 会核对 Hook 注册与 matcher、托管规则和归属状态。它不审计 `permissions.additionalDirectories`，由用户按需设置。

auto 模式的命令权限配置也不是安全边界。守卫只对可见的工具输入做尽力检查，不是沙箱，也不是完整安全边界：`xargs` 管道可能间接转发或生成路径，脚本可在内部写入审核方仓库，文件目标也可能在检查后、实际使用前变化（TOCTOU）。它不约束通过 `!` 运行的命令或 Claude Code 外部进程。不要用这个 Hook 替代命令审查或仓库权限控制。审核方路径缓存位于 `${XDG_CACHE_HOME:-$HOME/.cache}/drsg/superpowers-docs/reviewer-cache.json`。

## 权限护栏（可选）

不要求就不装。`--permission-guard DIR` 往 `DIR/.claude/settings.local.json` 加入 `git commit` / `git push` / `gh pr create` 的 ask 规则和只读的窄 allow 规则；`--reviews-dir DIR` 在 `~/.claude/settings.json` 里告诉 auto 模式分类器：DIR 下的脚本在 Write 里原样展示过之后可以运行；`--prune-broad` 同时从项目文件里删掉 `Bash(python3 *)` 这类规则；`--self-commit` 不写 `git commit` 的 ask 规则（之前写过的会删掉），并加一条 auto 模式规则，允许本会话把自己的改动提交到本地，push、PR、tag 和发版照旧要问，只有你的全局 `CLAUDE.md` 允许未经审核的本地提交时才用它。这几个选项都不需要 `--project`、drsg 二进制或正在运行的 daemon。详见 [tools/README.zh-CN.md](tools/README.zh-CN.md#权限护栏permission-guardpy)。

```bash
/tmp/drsg-harness-kit-*/setup.sh --permission-guard /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --permission-guard /path/to/project --prune-broad \
  --reviews-dir /path/to/workspace/reviews
/tmp/drsg-harness-kit-*/setup.sh --permission-guard /path/to/project \
  --reviews-dir /path/to/workspace/reviews --self-commit
```

## 启动前选模型（可选）

picker 程序文件会随 runtime tools 一起部署，但全新安装默认不启用。安装或更新时明确传 `--model-picker`，才会在 `~/.bashrc` 添加一行，source `~/.drsg-memory/tools/claude-model-picker.sh`。开新 shell 后运行 `claude`，即可在会话开始前选择模型。除非设置了非空的 `CLAUDE_PICK_MODELS`，`tools/claude-model-discovery.py` 每次会实时查询配置的网关模型列表，机器执行预算为 2 秒（不含等待确认）；不读取或写入 Claude Code 的 gateway model cache。标签显示网关声明的 `max_input_tokens` 输入上限；它不等同于独立的最大总上下文窗口。容量缺失或非法时显示“输入上限未知”，不是零，模型仍可选择。只有合法输入上限至少为 1,000,000 时，裸模型 ID 才加 `[1m]`；传给 `--model` 的是最终路由 ID，不是展示标签。查询失败时退回静态选项 `opus sonnet haiku fable`。输入菜单数字，或直接输入任意模型名或完整 ID；直接回车使用 settings.json 里的 `model`；Ctrl+C 什么都不启动。

```bash
claude  # 会话开始前选择模型
```

辅助程序按顺序读取进程环境、`$CLAUDE_CONFIG_DIR/settings.json`（默认 `~/.claude/settings.json`）、当前工作目录的 `.claude/settings.json`、`.claude/settings.local.json` 中的 `env` 值，后者覆盖前者；不向父目录查找，请从项目目录启动。非空 `ANTHROPIC_API_KEY` 只作为 `x-api-key` 发送；否则非空 `ANTHROPIC_AUTH_TOKEN` 只作为 Bearer 发送。这两种显式凭据优先于 `apiKeyHelper`，够用时不询问也不执行 helper。

没有显式凭据时，可使用同一组配置文件中的 `apiKeyHelper`，项目 local 覆盖项目、项目覆盖用户配置。每次执行前，选单只显示来源类别，并询问 `Run it once for this model query? [y/N]`；只有单个 `y` 或 `Y` 同意本次查询，不保存许可或凭据。请先检查配置：这会以你的权限、当前目录和合并环境运行 `/bin/sh` 命令，不是沙箱，也不代表 Claude Code 的工作区已信任；命令原文和输出不展示。helper 无标准输入，在查询共用的 2 秒机器预算中最多用 1 秒，等待确认不计时。输出上限 4096 字节，只接受非空、无空格和内嵌换行的可打印 ASCII token（允许一个末尾 LF/CRLF），同一个值发 `x-api-key` 和 Bearer。会清理 helper 进程组内普通背景进程；不能约束主动脱离进程组的程序。

拒绝、配置或输出非法、helper 失败/超时均退回静态菜单，不用匿名请求重试；仍可手填模型 ID。非交互发现不执行 helper；不跟随 HTTP 重定向，不使用 Claude Code OAuth 凭据，Ctrl+C 取消启动。这里不模拟 Claude Code 的所有配置、策略与刷新规则。

```bash
claude  # 从项目根目录启动；询问 helper 许可时输入 y 或 n
CLAUDE_PICK_MODELS='opus sonnet' claude  # 跳过实时查询与 helper
```

例如输入 `y`，再输入模型编号，即执行一次查询；输入 `n`，再在静态菜单手填完整模型 ID，则不运行 helper。需要交互登录或超过 1 秒的 helper 会降级。

同一个函数也可以在模型菜单后显示项目专属的 Event 车道菜单，运行时辅助程序为 `claude-lane-picker.py`。默认关闭；从项目根目录启动时，在当前工作目录创建 `.drsg/lanes` 即启用（不会向父目录查找），每行一个车道名，名称必须符合 `[A-Za-z0-9._-]+`。现有的 `lease.<车道>.json` 车道也会列出。空文件也会启用菜单，此时直接回车仍选择默认车道。菜单显示仍存活的 owner；选择被占用的车道前会询问是否继续。该信息只是提示，菜单显示后租约仍可能变化。它只读本地租约文件，不接管租约，也不查询 daemon。

```text
Event lane for this session (Enter = default lane, Ctrl+C = cancel):
  1) alpha（空闲可用）
> 1
```

设置 `CLAUDE_PICK_LANES=0` 可单次关闭车道菜单。它与 `CLAUDE_PICK_MODEL=0` 相互独立：后者只跳过模型菜单。父 shell 已设置 `DRSG_EVENT_LANES`（包括空值）时不显示车道菜单，并原样传给子进程。例外是它和 `CLAUDECODE` 一起被继承下来时：Claude Code 会把 `CLAUDECODE` 传给子进程，说明这个值来自另一个 Claude 会话（例如在它的 Bash 工具里启动的 tmux 服务器），picker 会打印 `Ignoring DRSG_EVENT_LANES=…`，照常显示车道菜单，也不把这个值传给子进程；在这种 shell 里要手动指定车道，先 `unset CLAUDECODE`。菜单中直接回车不会给子进程设置该变量；选中的名字只传给这一次 Claude 进程。也可不弹菜单而手动指定，例如 `DRSG_EVENT_LANES=alpha,beta claude --resume`。resume 时改选车道后，首次可见的提示会显示当前车道，并说明之前的车道声明已失效。

```bash
/tmp/drsg-harness-kit-*/setup.sh --model-picker  # 安装/更新时显式启用
~/.drsg-memory/tools/claude-model-picker-config.sh enable  # 单独开启
~/.drsg-memory/tools/claude-model-picker-config.sh disable # 单独关闭
cd /path/to/project      # 从含有 .claude/settings.local.json 的项目目录启动
claude --resume           # 先发现网关模型，再进会话选择列表
CLAUDE_PICK_MODEL=0 claude # 这一次跳过模型菜单
CLAUDE_PICK_MODELS="opus fable" claude   # 手动指定选单
```

不带 `--model-picker` 的普通安装/更新不会改变已有开关状态。开启或关闭会修改 `~/.bashrc`，需在新 shell 中生效。

### 状态栏显示车道

默认关闭。开启后 Claude Code 状态栏显示钩子和待办轮询实际认的车道；有项目启用了 Codex 时，[Codex 的状态栏](#codex可选按项目开启)也显示：

| 标签 | 含义 |
|---|---|
| `lane:default`、`lane:a`、`lane:a,b` | 前台会话（车道名排序，去掉重复和不合法的） |
| `lane(bg):a`、`lane(bg):default` | 后台会话：用 `DRSG_BG_LANES` 声明了，或没声明 |
| `lane(bg?):default` | 后台会话的 `DRSG_BG_LANES` 认不出或用不了；原因看 SessionStart 车道行 |
| `lane:只读` | 只在 Codex 里出现：这个会话不接 Event |
| `lane:?` | 算不出车道 |

```bash
/tmp/drsg-harness-kit-*/setup.sh --lane-statusline    # 安装/更新时启用
~/.drsg-memory/tools/lane-statusline-config.sh enable   # 单独开启
~/.drsg-memory/tools/lane-statusline-config.sh disable  # 撤销 kit 添加的内容
```

不带 `--lane-statusline` 的 `setup.sh` 也会把旧版 kit 写的状态栏命令升级到新形态，并打印一行说明；手动升级用 `enable`。降级 kit 之前先执行 `disable`：旧版认不出新命令。

`statusLine` 是简单的 claude-hud 命令时，会追加 `--extra-cmd` 并设置 `CLAUDE_HUD_ALLOW_EXTRA_CMD=1`，即允许 HUD 每次刷新执行这条 shell 命令。没有配置 `statusLine` 时，写一条只打印车道的命令。其他状态栏、已有 `--extra-cmd` 或复合命令一律不改，命令退出 1。重新安装 HUD 状态栏可能去掉车道显示，再执行一次 `enable`。显示的是声明的车道，不代表已取得租约。`install.sh --audit` 不检查 `statusLine`。

以下情况两个菜单都不弹：stdin 或 stdout 不是终端；参数含 `-p`/`--print`、`--help` 或 `--version`；子命令（`claude mcp …`、`claude attach …`）。显式 `--model` 只跳过模型菜单；已配置项目车道菜单时仍会显示。它是一个 shell 函数，不是包装进程，所以待办轮询仍能找到它要绑定租约的那个 Claude Code 进程。只支持 bash。`CLAUDE_PICK_FORCE_TTY=1` 只给测试用：把 stdin 和 stdout 当成终端。

## Codex（可选，按项目开启）

Codex 会话可以用同一套记忆、Event 列表、代码图和守卫。`setup.sh` 总会为项目装好 Claude Code，其他 agent 要指定才启用：

```bash
./setup.sh --project /path/to/project              # 只有 Claude Code
./setup.sh --project /path/to/project --codex      # 再启用 Codex，可重复运行
./setup.sh --project /path/to/project --no-codex   # 关闭 Codex；关掉最后一个项目时，用户级的内容一并清掉
```

启用过的 agent 会一直保留，直到你关掉它：以后运行 `--project` 或 `--all-projects` 不带这个选项也会更新它。运行结束时有一行列出这个项目启用了哪些 agent。

然后开一个新终端，在项目里启动一次 `codex`，信任它列出的 9 条钩子，再发一句话（`hi` 就行）。以后升级 kit 一般不会再问，因为钩子命令不变，变的只是它背后的脚本。如果开启 Codex 时条数更少，要再信任一次新增的几条：只有 3 条时，会话不会被 Event 唤醒；只有 8 条时，缺[脚本核对](#只运行审过的脚本ego-script-guardpy)。**跳过这一步，`codex exec` 会在没有守卫的情况下运行，而且不提示。** `install.sh --audit` 会向 Codex 查询哪些钩子已信任，并报出缺失的配置；升级改过的钩子要重新信任一次，`setup.sh` 也会点名：

```bash
~/.drsg-memory/tools/install.sh --audit
```

项目里只写 `AGENTS.md`，其余都在你的主目录下：`~/.codex/hooks.json`、`~/.codex/config.toml` 里几处带标记的条目（三个 MCP 服务和规则文件的大小上限）、`~/.codex/AGENTS.md` 里一个带标记的小节、这一节引用的规则文件 `~/.codex/drsg/`、`~/.codex/rules/drsg.rules`、`~/.agents/skills/` 下两个链接、`~/.bashrc` 末尾一行，以及项目名单 `~/.drsg-memory/codex.json`。其他设置不动；你自己定义过的同名条目会保留并提示。记忆服务的 token 不会写进 Codex 配置。

| | Claude Code | Codex |
|---|---|---|
| 记忆摘要和召回 | 有 | 有 |
| Event 和车道 | 接收、被唤醒、关闭、接管 | 在 bash 终端里敲 `codex` 启动的会话一样；否则只能看、发、回复 |
| 你要求的提交、推送、`gh pr create` | 由权限模式决定：auto 模式检查后直接执行，不弹框；其他模式会问你 | 一样：「Approve for me」检查后直接执行，不弹框；「Ask for approval」会问你。用 `/permissions` 切换 |
| 按验收判定提交 | `~/.claude/CLAUDE.md` 里有你写的例外时可以 | `~/.codex/AGENTS.md` 里也有这个例外时，能接 Event 的会话可以 |
| `git -C 目录 commit` | 正常执行 | 正常执行，实际运行的是 `cd 目录 && git commit` |
| 带变量、重定向或子 shell 的提交命令 | 由权限模式决定 | 拒绝，并提示可用的写法，因为 Codex 的规则看不到它 |
| 项目规则 | `CLAUDE.md` | `AGENTS.md`；kit 在两份里写同样的规则 |
| 代码图 daemon 没运行时，开会话就拉起 | 有，运行过 `codegraph.sh install` 的仓库 | 有，建过代码图的仓库 |
| 状态栏显示 Event 车道 | 用 `--lane-statusline` 开启 | 一样 |
| 压缩交接 | 模型写，给下一个会话 | kit 从会话记录整理，给本会话和下一个会话 |
| 把会话改过的文件、跑过的命令和失败次数记进记忆 | 有 | 有 |
| 停下前的提醒：把工具调用写成了文字、要等审核方却没发请求 | 有 | 有 |
| `agent-efficiency-retro` 复盘 | 有 | 有，加 `--agent codex` |
| 模型菜单 | 有 | 没有 |

- 照常在项目里敲 `codex`，进去就能接 Event：

  ```bash
  codex                              # 项目里有 .drsg/lanes 时先出车道菜单，和 claude 一样
  codex resume --last                # codex resume <ID>、codex fork … 也可以
  DRSG_EVENT_LANES=alpha,beta codex  # 指定车道，不出菜单
  CODEX_PICK_LANES=0 codex           # 这一次不出菜单
  command codex                      # 原样的 Codex：对 Event 只读
  ```

  `~/.bashrc` 把 `codex` 定义成 shell 函数：加上 `--no-daemon`；你没写提示词时，再带一句开场语 `接待办（由 kit 自动发送）`。钩子会拦下这句话，显示本会话负责哪条车道，不调用模型；已经在等的 Event 随后开始处理。从 `codex resume` 的列表里选会话，或者带 `--image` 时，要自己先发一句话。`codex exec` 等子命令、不在终端里启动、`--worktree`、`--cloud`、`--remote`，以及别的目录，都原样运行。只支持 bash。不想用这个函数，在 `~/.bashrc` 那一行前面加 `#`，`setup.sh` 不会再改回来。

  空闲的会话约 70 秒内开始处理新 Event，正忙时等这一轮结束。Claude Code 和 Codex 会话共用车道：每条车道只有一个 owner，它退出后由别的会话接管。这样启动的会话，关掉终端就结束。Codex 后台共用进程里的会话（编辑器插件、`codex agents`、`command codex`）仍然只读，因为那里几个会话的车道会混在一起，关掉终端后还会继续执行。
- 唤醒会话的那句话（`【待办轮询】…`）看起来像是你发的，其实是 kit 的固定文字，里面写明了不构成你的授权；Event 正文随附在旁边。已经没有要处理的 Event 时，钩子会拦下它，不调用模型。
- 以这句话开头的会话，在 `codex resume` 列表里显示为“发件项目：Event 摘要”。你自己开始或起过名字的会话，标题不变。当前窗口里要重新进入这个会话才显示新名字。
- 底部状态栏的 Event 车道默认关闭：

  ```bash
  ./setup.sh --lane-statusline                                    # Claude Code，以及有项目启用时的 Codex
  python3 ~/.drsg-memory/tools/codex_config.py statusline on      # 只开 Codex
  python3 ~/.drsg-memory/tools/codex_config.py statusline off
  ```

  从下一个会话起生效，对所有目录有效。开启后整行由 kit 来画：模型、目录、会话名、上下文用量，在使用 kit 的项目里还有车道。只能看 Event 的会话显示 `lane:只读`。你在 `/statusline` 里选过别的，就保留你的；想彻底改回去，用 `statusline off`。
- 压缩之后（`/compact` 或自动压缩），会话在下一步就会收到一份交接：分支和 HEAD、未提交的文件、没关的 Event、计划列表（Codex 没有给 OpenAI 的模型提供这个工具，用它们时没有这一项）、失败后没有再成功过的命令、用过的文档、你最近说的话（逐字）和最后两条回复。如果压缩后直接退出，由这个项目的下一个会话收到，Codex 或 Claude Code 都可以，规则和[压缩交接](#压缩交接)一节相同。Codex 自己的压缩摘要是加密的，也不接受附加要求，所以这份交接由 kit 整理事实，不调用模型：“为什么这样决定”可能缺。只能看 Event 的会话，交接只给同类会话。用 `DRSG_COMPACT_HANDOFF=0 codex` 启动可以关掉。
- `agent-efficiency-retro` 也能复盘 Codex 会话。可以直接问 Codex“这个项目的会话为什么慢”，也可以自己运行；路径填项目路径，在子目录里开的会话也算：

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent codex --project /path/to/project --since 2026-12-27T00:00:00Z
  ```

- 一个 Codex 窗口里有几个对话时（`/new`、`/fork`、`/resume`），Event 由你最后说话的那个处理；切过去之后、发第一句话之前到达的，仍由上一个对话在后台处理。
- 不在名单里的仓库，只有凭据文件守卫和提交检查生效；它自带的 `.drsg/env` 和 `.claude/hooks/` 会被忽略。
- 用户级规则和 Claude Code 用的是同一套，只是换成了 Codex 的写法：工具名和文件路径。两套互不引用，每次运行 `setup.sh` 都会一起更新。
- 项目的 `AGENTS.md` 会得到和 `CLAUDE.md` 一样的几段：Event、压缩交接、归档路径、代码图，各有标记围住；标记之外是你自己的内容，不会动。`CLAUDE.md` 被 git 忽略时，新建的 `AGENTS.md` 也会被忽略（写进 `.git/info/exclude`）；文件已被 git 跟踪时，这几段会出现在 `git diff` 里。`--no-compact-instructions` 和 `--no-superpowers-docs` 对两份都有效，前者还会去掉 `AGENTS.md` 里的 Event 一段。
- `CLAUDE.md` 里有 `@AGENTS.md` 时不用去掉。kit 不往 `AGENTS.md` 里写，否则 Claude Code 会把两套都读进去；Codex 在新开会话、`/clear` 和压缩之后收到同样的几段。恢复的会话沿用它开始时收到的那份。
- `CLAUDE.md` 和 `AGENTS.md` 是同一个文件时，不写入项目规则，`--codex` 会说明原因。把 `AGENTS.md` 改成单独的文件，再运行一次 `--codex`。
- 你自己写在 `~/.claude/CLAUDE.md` 和项目 `CLAUDE.md` 里的内容不会复制过去。要让 Codex 遵守的，写进 `~/.codex/AGENTS.md`，放在标记小节之外。
- 要让 Codex 在审核方授权某棵 tree 时提交一次：把 `~/.claude/CLAUDE.md` 里的提交授权例外（文字见[跨项目审核与验收](#跨项目审核与验收可选)）抄到 `~/.codex/AGENTS.md`，放在标记小节之外；你对提交身份有规定的，也一起抄。kit 不会代抄。没抄时，会话只会把授权内容告诉你。审核方就是 `~/.drsg-memory/commit-auth.json` 里那个，和 Claude Code 共用。Codex 只通过 `commit_auth_apply` 工具提交，它会核对分支、父提交、文件和 tree，不弹框；没有结构化字段的授权不提交，只告诉你。
- claude-code-router 停用 Codex 配置时，可能替换或删掉 `~/.codex/config.toml`，信任记录和 MCP 服务会一起丢失：重跑 `--codex`，再信任一次钩子。

### 在 Codex 里用自己的端点

要让 Codex 使用网关或别的服务商，给出到 `/v1` 为止的地址：

```bash
~/.drsg-memory/tools/codex-endpoint.py set http://127.0.0.1:3458/v1   # 会问 API 密钥，输入时不显示
~/.drsg-memory/tools/codex-endpoint.py set https://gateway.example/v1 --model NAME   # 指定默认模型
~/.drsg-memory/tools/codex-endpoint.py set http://gateway.example:3458/v1 --plain-http      # 可信内网里的另一台机器
~/.drsg-memory/tools/codex-endpoint.py status                         # 现在用哪个端点、通不通、几个模型
~/.drsg-memory/tools/codex-endpoint.py models                         # 端点的模型变了，或者 Codex 升级之后
~/.drsg-memory/tools/codex-endpoint.py off                            # 恢复原来的设置
```

之后重启 Codex，后台服务用 `codex app-server daemon stop` 停掉。`/model` 会列出端点的全部模型。`set --model 名称` 指定默认模型；端点在 `/v1/models` 不提供列表时必须写。地址和密钥会先试一遍：有问题就说明原因，什么都不改。

- 端点必须支持 Responses API。同一时间只有一个这样的端点，对所有项目有效；`setup.sh` 不会自动配置。
- 密钥存在 `~/.codex/drsg-endpoint/api.key`，只有你能读，Codex 自己从这里取，不需要环境变量。`config.toml` 顶部加三行，另加两个带标记的小节；其他内容不动，你自己写的服务商配置也保留。
- 端点没说明上下文大小的模型按 20 万 token 算，命令会列出是哪些。在 `~/.codex/drsg-endpoint/models.json` 里改 `context_window` 和 `max_context_window`，以后运行会保留。Codex 不认识的模型套用一个它认识的模型的设置，所以列出的推理强度可能不符。
- 系统设了代理时，Codex 连本机的端点也会去问代理，然后卡住。`set` 和 `status` 会提醒；把 `127.0.0.1,localhost` 加进 `no_proxy`。
- 用 `http` 连别的机器会被拒绝，因为密钥在途中能被看到。在可信的内网里可以加 `--plain-http`。
- claude-code-router 自己在管理 `config.toml` 时，先停用它的 Codex 配置。

## dsh（可选，按项目开启）

[dsh](https://github.com/deepseek-ai/deepseek-harness)（deepseek-harness）是 DeepSeek 官方的 agent，目前是开发者预览版。kit 支持它的网页版 `dsh web` 和 `dsh headless`。会话能用上记忆、代码图、kit 的守卫和规则，`dsh web` 的会话还能接 Event。

需要 Node 24.22.3 以上的 24 版，或 26.13.1 以上，还要装 dsh 本身。kit 用 0.3.0-rc.5 测过；其他版本只在检查时提示，不拒绝：

```bash
npm install -g @deepseek-ai/dsh@0.3.0-rc.5
./setup.sh --project /path/to/project --dsh      # 可以和 --codex 一起写
cd /path/to/project && dsh web
```

关闭用 `./setup.sh --project /path/to/project --no-dsh`，最后一个项目关闭时全部移除。`~/.drsg-memory/tools/install.sh --audit` 能看出配置是不是最新的。

- 会话开始时收到记忆摘要和没关的 Event，提问时召回相关记忆，和 Claude Code 一样。
- `dsh web` 的会话能接 Event：空闲时约 70 秒内开始处理新的 Event，正忙就等这一轮结束。Claude Code、Codex 和 dsh 的会话共用车道，每条车道只有一个会话负责。同一个 `dsh web` 里目录和车道都相同的会话，由最早打开的那个负责；把它归档，或者 `dsh web` 停掉，就由别的会话接管。想自己换，就让某个会话接管 Event。
- 关掉浏览器后仍会继续处理，停掉 `dsh web` 才停。点开旧会话看一眼，也可能让它开始处理积压的 Event。`dsh headless` 和子 agent 不接 Event。
- 项目里有 `.drsg/lanes`（每行一个[车道名](#启动前选模型可选)）时，新会话先问用哪条 Event 车道，和 `claude`、`codex` 的菜单一样：

  ```bash
  printf 'alpha\nbeta\n' > .drsg/lanes     # 开启提问
  dsh web                                  # 每个新会话都会问
  DRSG_EVENT_LANES=alpha,beta dsh web      # 所有会话都用这几条，不问
  ```

  可以选几条，也可以填新的名字。跳过就是默认车道；直接关掉提问，会话照常能用，但不接 Event，下次打开时再问。重新打开会话或重启 `dsh web` 后沿用上次的选择；要改，在会话里输入 `/lane`。
- 网页上，会话标题旁边显示它的车道（发出第一条消息之后才有）：`lane:alpha`、`lane:default`；`lane:alpha（排队）` 表示这条车道由别的会话负责，这个会话在等；`不接 Event` 表示没有车道。
- `/compact` 和自动压缩与 Claude Code 相同：kit 要求 dsh 的摘要多写一节「交接」；你下一次发消息时，这个会话会重新收到会话开头的说明；项目的下一个会话（三种 agent 都算）开头就能看到这份摘要。压缩过的会话还开着时，新会话只会被告知有一份交接；归档那个会话，或者停掉 `dsh web`，才会交给别的会话。`DRSG_COMPACT_HANDOFF=0` 关掉交接。
- 一轮结束前，kit 和在 Claude Code 里一样做两项提醒：模型把工具调用写成了文字，或者在等审核方却没发请求。每轮最多提醒一次，模型会因此多走一步。
- 由 Event 开头的会话以它命名：`发件项目：摘要`，摘要取前 40 个字。已经有名字的不改。
- 会话归档或 `dsh web` 停掉时，它动过的文件、跑过的命令和工具失败次数会写进记忆，和 Claude Code 会话结束时一样。效率复盘也能读 dsh 的记录：

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent dsh --project /path/to/project --since 2026-12-28T00:00:00Z
  ```

- 要让 dsh 在审核方授权某棵 tree 时提交一次：把 `~/.claude/CLAUDE.md` 里的提交授权例外（文字见[跨项目审核与验收](#跨项目审核与验收可选)）抄到 `~/.dsh/AGENTS.md`，放在标记小节之外；你对提交身份有规定的，也一起抄。kit 不会代抄。
- 工具运行前，和 Claude Code 里相同的守卫会拦下：读凭据文件、命令里带密钥、往审核方仓库的归档目录以外写文件。
- 运行 `git commit`、`git push`、`gh pr create` 和 `graph_cypher` 查询之前怎么处理，看会话的权限模式：

  | 会话 | 结果 |
  |---|---|
  | `dsh web`，默认模式 | 弹窗问你 |
  | 自动审核 | 由它判断，kit 不再问一次。kit 自己的 Event 工具（发送、回复、关单、按授权提交）不经过它，否则每次都会因为没有你的话而被拦下。会话在处理 Event、你还没说过话时，仍会弹窗问你 |
  | 完全访问 | 直接执行 |
  | 默认模式会话的子 agent | 拒绝，并让它交回主会话执行 |
  | `dsh headless`，默认模式 | 拒绝，因为没有人可以问 |

- 规则：公共规则写在 `~/.dsh/AGENTS.md` 的一个标记小节里，较长的几份放在 `~/.dsh/drsg/`；你自己写在那个文件里的内容不动。项目的 `AGENTS.md` 得到和 [Codex](#codex可选按项目开启) 相同的几段，两者共用一份，两个都关闭才删除。`CLAUDE.md` 里有 `@AGENTS.md` 时不用去掉：kit 不写文件，由插件把这几段加进会话。
- 这样 dsh 只读 `AGENTS.md` 和 `AGENTS.local.md`，不再读 `CLAUDE.md`。这对你在 dsh 里打开的所有目录都生效；项目里没有 `AGENTS.md` 的，把要 dsh 遵守的内容写进一份。
- 守卫只认得 dsh 默认提供的工具。终端、`run_code` 等你自己另外启用的工具不检查。
- `drsg`（记忆）和 `codegraph`（代码图）两组工具在所有目录里都有；kit 往会话里加的内容和守卫只限开启了的项目。
- kit 在 `~/.dsh/cordis.patch.yml` 开头写一个标记小节，把 skills 链接到 `~/.agents/skills/`，写入上面说的规则，项目名单记在 `~/.drsg-memory/dsh.json`。你自己在那个文件里的内容不动，和 kit 冲突时以你的为准。设置了 `DSH_HOME` 时，和 dsh 自己一样，写到它指的目录，不写 `~/.dsh`。记忆的令牌不会写进 dsh 的任何文件。
- kit 的部分出错时，dsh 照常工作，`~/.drsg-memory/logs/dsh.log` 里记一行。出错的是守卫时，带 `git` 或 `gh` 的命令按提交处理。
- 用 DeepSeek 官方接口时，dsh 默认还会上传完整的会话日志，里面包括会话中出现的记忆和 Event。可以在 设置 → 通用 → 数据管理 里关掉。

## Antigravity（可选，按项目开启）

kit 支持 Google Antigravity 的终端版 `agy`。会话能用上记忆、代码图、kit 的守卫和规则，能发送和回复 Event；开着的窗口还会被新的 Event 唤醒。

需要装好 `agy` 并登录。kit 用 1.6.7 测过；其他版本只在检查时提示，不拒绝：

```bash
./setup.sh --project /path/to/project --antigravity      # 可以和 --codex、--dsh 一起写
cd /path/to/project && agy
```

关闭用 `./setup.sh --project /path/to/project --no-antigravity`，最后一个项目关闭时全部移除。`~/.drsg-memory/tools/install.sh --audit` 能看出配置是不是最新的。

- 会话开始时收到记忆摘要和没关的 Event，提问时召回相关记忆，和 Claude Code 一样。用 `agy -c`、`agy -r` 继续的会话，以及压缩过的会话，会重新收到摘要。
- `agy` 的窗口不显示钩子给用户的话，所以由模型在回答开头转告，例如有哪些没关的 Event；`agy -p` 不转告，输出保持干净。
- 压缩之后，会话会收到 kit 从会话记录整理的交接：用过的文档、没解决的报错、你最近说的话、它最后两条回答。窗口关掉后，由同一车道的下一个会话接手，Claude Code 和 Codex 的会话也算。压缩完直接关掉窗口也有交接：能接 Event 的窗口关掉时立刻写；其他窗口等下一个会话开始时才写，再下一个会话才看得到。
- 想让一个项目的会话早点自动压缩，把上限写进它的 `.drsg/agy-compact`，相当于 Claude Code 的 `CLAUDE_CODE_AUTO_COMPACT_WINDOW`：

  ```bash
  cd /path/to/project
  echo 300000 > .drsg/agy-compact                # 改回 agy 的默认：rm .drsg/agy-compact
  AGY_CLI_AUTO_COMPACT_OVERRIDE=200000 agy       # 只改这一次，比文件优先
  ```

  写一个 token 数，`300000` 或 `300K`，最少 50000：再小的话 `agy` 自己的说明就可能放不下，每句话都报错。写得不对时，启动时提示一行，用 `agy` 的默认。从下次启动起生效，`agy -p` 也算；要通过下面说的 shell 函数启动，`command agy` 不读它。在窗口里用 `/context` 核对，应当有 `Auto-compact at 300.0k tokens (overridden by …)`；超过模型上限的数 `agy` 不采用，也不提示，这里会写 `server default`。状态行里的上下文按这个上限算。没有这个文件时用 `agy` 的默认，Gemini Helium 是 512k（1.6.7）。
- 模型停下时，遇到和 Claude Code 里一样的情况，kit 让它继续一次：把工具调用写成了文字，或者说要审核方帮忙却没有发出请求。
- 窗口关掉后，其中各会话改过的文件、跑过的命令、工具报错记进记忆，和 Claude Code 会话结束时一样。能接 Event 的窗口立刻记，其他窗口等下一个会话开始时补记。效率复盘也能读 agy 的记录：

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent antigravity --project /path/to/project
  ```
- 工具运行前，和 Claude Code 里相同的守卫会拦下：读凭据文件、命令里带密钥、往审核方仓库的归档目录以外写文件。前两项在所有目录生效，第三项只限开启了的项目。`run_workflow` 的脚本做了什么不检查。
- 运行 `git commit`、`git push`、`gh pr create` 和 `graph_cypher` 查询之前先问你，所有目录、包括子 agent 都一样：

  | 会话 | 结果 |
  |---|---|
  | `agy` | 弹窗问你，设置了允许所有命令也问 |
  | `agy -p` | 拒绝，这次运行到此结束 |
  | `--dangerously-skip-permissions` | 直接执行 |

- 每个会话都有四个 Event 工具：`event_list`、`event_post`、`event_reply`、`event_fetch`，对它说“把这件事发给某项目”即可。子 agent 只能看。
- 要接 Event，安装后开一个新的 shell，照常启动窗口。安装前就开着的终端先运行 `source ~/.bashrc`，否则启动的是原版 `agy`，Event 只能看。`type agy` 显示 `agy is a function` 就对了：

  ```bash
  cd /path/to/project
  agy                                # 有 .drsg/lanes 时先问用哪条 Event 车道
  agy -c                             # 继续上次的会话，其余相同
  DRSG_EVENT_LANES=api agy           # 直接指定车道，不出菜单
  AGY_PICK_LANES=0 agy               # 这一次不出菜单
  AGY_WAIT=1 agy                     # 一打开就接 Event，会调用模型
  command agy                        # 原样启动：Event 只能看
  ```

  `~/.bashrc` 把 `agy` 定义成 shell 函数，补上 `--no-server`、状态行里的文件夹名、车道和用量；没写提示词时再补开场消息 `kit-opening`，因为 `agy` 的钩子从第一句话开始才运行。钩子会拦下这句话，显示车道和没关的 Event，不调用模型。你自己配了状态行，或命令行里写了 `--settings` 时，kit 不改，也就不显示这几样。`agy -p`、`agy mcp` 这类子命令、`--hub`、`--server`、`--remote-agent` 和其他目录都原样运行。不想要这个函数，把 `~/.bashrc` 里那行注释掉，再用 `agy --no-server` 启动并自己发第一句话。

  状态行是 `my-project · lane:default · 上下文 50% (200k/400k) · 5小时剩 99%(4h) · 周剩 78%(5d)`：当前文件夹名、车道、上下文、额度。上下文是**已用**比例，括号里是已用的 token 数和自动压缩的上限，第一次回答之后才有。额度是这个模型 5 小时额度和周额度的**剩余**比例，括号里是距离重置的时间，启动几秒后出现。`/usage` 列出全部额度。想自己选，用 `/config` 里的 **Usage Indicators**；`~/.gemini/antigravity-cli/settings.json` 里有了 `usageIndicators`，kit 就不再改，写成 `[]` 是全部不显示。其中有 `context`、`quota` 时，状态行里仍显示对应的那几项，下次启动生效；`agy` 自己还会在状态行上方画 `ctx 50%`，在模型名后面画剩得最少的那一份额度。

  你说第一句话之后，窗口才开始接 Event。在那之前它不占车道，别的窗口可以用这条车道；新来的 Event 先等着。原因是空闲的 `agy` 只能由后台命令结束来唤醒，而这条命令只有模型能启动。想让窗口打开后不用你说话就干活，用 `AGY_WAIT=1 agy` 启动：模型会用一两句话回答开场消息，窗口马上开始接 Event。

  之后来了新 Event，空闲的会话自己开始新一轮；正在干活的会话在下一步收到正文。处理完用 `event_done` 关闭。一个窗口里换着用几个会话时，由你最后说过话的那个接。连在共享 `agy server` 上的窗口、`agy -p`、桌面版和 IDE 只能看。
- 这样的会话在任务列表里有一条后台命令 `: waits for Events; …`。等待时不耗模型；它一结束会话就醒来，模型会再启动一条。你把它停掉的话，下一轮结束时模型会重新启动它。
- 想让它在审核方授权后提交一次，把 `~/.claude/CLAUDE.md` 里的提交例外（原文见[跨项目审核](#跨项目审核与验收可选)）抄到 `~/.gemini/AGENTS.md`，写在 kit 的标记小节外面。这次提交不弹窗，由工具核对审核方、分支、父提交、文件和 tree；其他提交照旧弹窗。
- 在开启了的项目里，这四个工具、`codegraph` 的查询和记忆的只读查询不弹窗。其他 MCP 工具，例如写记忆的，由 `agy` 自己询问。
- 规则：公共规则写在 `~/.gemini/AGENTS.md` 的一个标记小节里，较长的几份放在 `~/.gemini/drsg/`；你自己写在那个文件里的内容不动，`GEMINI.md` kit 不碰。项目的 `AGENTS.md` 得到和 [Codex](#codex可选按项目开启) 相同的几段，几种 agent 共用一份，全部关闭才删除。`CLAUDE.md` 里有 `@AGENTS.md` 时不写文件，由钩子把这几段加进会话。
- `agy` 读 `AGENTS.md` 和 `GEMINI.md`，不读 `CLAUDE.md`；每份只读前 24,000 字节，超出时 `--audit` 会指出是哪一份。
- kit 在 `~/.gemini/config/hooks.json` 里加一个名为 `drsg-harness-kit` 的钩子，在旁边的 `mcp_config.json` 里加 `drsg`（记忆）、`drsg-events` 和 `codegraph`（代码图）三组服务，把 skills 链接到 `~/.agents/skills/`，项目名单记在 `~/.drsg-memory/antigravity.json`。这两个文件里的其他内容不动；你自己有同名的服务时以你的为准。记忆的令牌不会写进 Antigravity 的任何文件。桌面版和 IDE 也读这两个文件，但 kit 没有在那里测过。
- kit 的部分出错时，`agy` 照常工作，`~/.drsg-memory/logs/antigravity.log` 里记一行。出错的是守卫时，带 `git` 或 `gh` 的命令先问你。
- 从 SSH 进来的 shell 里，`agy` 到另一个位置找登录信息。明明登录过却说没登录时，在那个 shell 里再登录一次。
- `agy` 的自动模式在沙箱里运行命令。Ubuntu 23.10 起，没有 AppArmor 配置放行的程序不能建沙箱，这时 `agy` 不提供自动模式，`--audit` 会提示一行。下面的配置只放行 `agy`（kit 不会替你装；在 Ubuntu 上用 `agy` 1.6.7 试过，装好后重新启动 `agy`，`agy --mode auto` 的会话能被 Event 唤醒）：

  ```bash
  printf 'abi <abi/4.0>,\ninclude <tunables/global>\n\nprofile agy %s flags=(unconfined) {\n  userns,\n  include if exists <local/agy>\n}\n' \
    "$(readlink -f "$(type -P agy)")" | sudo tee /etc/apparmor.d/agy
  sudo apparmor_parser -r /etc/apparmor.d/agy     # 撤销：sudo apparmor_parser -R /etc/apparmor.d/agy && sudo rm /etc/apparmor.d/agy
  ```

## 其他 agent（opencode，以及任何支持 MCP 的）

kit 没有为它写钩子的 agent 也能当执行方，需要两样东西：

1. Event 工具，一个 stdio MCP 服务器。opencode 2 写在项目的 `opencode.json` 里：

```json
{"mcp": {"servers": {"drsg-events": {"type": "local", "command":
  ["python3", "/path/to/home/.drsg-memory/tools/mcp_events.py", "/path/to/project"]}}}}
```

2. Event 来了要有人启动它。`event-runner.py` 等待时不调用模型，每次唤醒把命令运行一次，新 Event 的说明作为最后一个参数：

```bash
./setup.sh --project /path/to/project
python3 ~/.drsg-memory/tools/event-runner.py /path/to/project -- opencode run --standalone --auto
```

`--standalone` 不能省：不加时由后台服务应答，它不知道是运行器在调用。`--auto` 会自动同意 opencode 本来要问的事，因为旁边没有人可问；觉得太宽就去掉它，在 `opencode.json` 里配权限。

这类 agent 没有 kit 的其他部分：没有守卫、简报、召回和会话记录。已用 opencode 2.2 验证；Antigravity 见[上面那一节](#antigravity可选按项目开启)。

## 重新连接后恢复待办轮询

用 `-c` / `--resume` 重新连接同一个 Claude 会话时，如果原会话是在 tmux 中启动的，优先用 `tmux attach` 回到原进程。另开一个相同会话的新进程可能让两个终端同时可见。只有旧进程的轮询器仍存活、处于空闲等待时，较新的进程才会接管 Event owner 租约；旧进程不会自动抢回租约。轮询器至少运行三秒后才会因待办唤醒模型，让宿主有时间接收 hook 的 stderr。

如果无法回到原进程，用户可在 `!` shell 中显式把当前项目的租约转给当前会话：

```bash
! python3 ~/.drsg-memory/tools/event-poller.py --take
```

此操作不会停止或杀掉旧进程，也不会立即轮询。当前进程的轮询器仍在运行时，会在下一个 tick 发现租约已转给本进程；否则要等之后的 Stop hook 才会启动轮询。如果旧轮询器已退出并唤醒了旧模型，仍开放的 Event 可能被再次通知和处理。只有能接受这种重复工作的可能性时，才使用此显式接管。命令会从本项目轮询状态文件推导会话身份；若 `CLAUDE_SESSION_ID` 可用，必须与推导结果一致；PID 匹配缺失或有歧义时会拒绝接管。仅供测试的 `EVENT_POLL_TEST_MIN_LIFETIME` 可缩短唤醒前至少三秒的等待。

## 跨项目审核与验收（可选）

分发的[执行方工作流](claude/CROSS-PROJECT-REVIEW.md)通过 Event 支持计划评审与实现验收。只有你在自己的全局 `~/.claude/CLAUDE.md` 指定了审核方项目（或当前任务明确指定审核方）才启用；kit 不会假定审核方，也不会替你写入此设置：

```text
跨项目审核方：/审核方项目的绝对路径
```

执行方按任务只读对应短文件：handoff、设计/计划评审、验收协作和请求协助读取 `~/.claude/CROSS-PROJECT-EXECUTION.md`；收到提交授权并准备提交时读取 `~/.claude/CROSS-PROJECT-COMMIT.md`。审核方或双重角色会话读取 `~/.claude/CROSS-PROJECT-REVIEW.md` 完整版，不读两份短文件。`setup.sh` 会安装三份文件，不会用 `@` 引入。可以这样检查文件是否已安装：

```bash
ls ~/.claude/CROSS-PROJECT-EXECUTION.md ~/.claude/CROSS-PROJECT-COMMIT.md ~/.claude/CROSS-PROJECT-REVIEW.md
```

任务分三级：A（核心架构、信任边界、跨服务契约）由审核方项目逐单决定，自己直接实现，或出完整设计、判据和实施计划交执行方实现；B（局部功能、文档、脚本）由执行方出计划并实现，交审核方评审；C（不到 100 行、一个包/模块且不碰 A 类边界）由本项目主模型直接处理，不发跨项目 Event，审核方手上已有上下文时也可以直接做。审核方在执行方仓库里实现时，每次提交由用户确认，提交后通知执行方 commit SHA。拿不准就升一级；B 级碰到 A 类边界时暂停并交审核方；第二次验收不通过则由审核方接手。

派单分判据、设计、执行计划三层（定义、七栏判据模板和例子见[《判据、设计、执行计划》](docs/zh/src/criteria-design-plan.md)）。评审先审设计、再审计划，结论分两行写；验收测试批准后执行方不改；审核方在同一棵 tree 上自己重跑；`验收不通过：` 后用方括号写原因类别，例如 `验收不通过：[漏测边界] …`，`agent-efficiency-retro` 据此统计首次验收通过率和原因分布。如果想由你自己确认判据后再派单，可以在全局 `CLAUDE.md` 里加一句（可选，kit 不会替你写）：

```text
A、B 级任务的判据（成功标准、边界情况、不做的事）先给我确认，再派给执行方。
```

### 审核方协助

如果下一步只有配置的审核方能处理——例如命令被拦后不得重跑、需要改审核方仓库文件、等待审核方判定，或起点/归属需要审核方核对——请在本回合结束前发送 `kind="handoff"` Event，`summary` 以 `请求协助：` 开头。正文必须包含四项： (1) 卡在哪一步；(2) 审核方要做的确切操作（逐字命令或要改的文件）；(3) 当前完整 tree；(4) 原始拦截/错误文本，密钥值先脱敏。不要附敏感文件内容或无关 transcript。若 `event_post` 自身被分类器拦截，不重试或换工具；请用户在审核方会话代为发出请求。例外：用户在本会话明确回复授权（如「可以」）后，被拦的命令可以原样重跑一次；再被拦就停，不换写法。Stop 再次调用时会因 `stop_hook_active` 放行。

审核方先核对 tree 和请求范围，只做明确请求的审核方工作；完成后用 `kind="handoff"` 回复，`summary` 以 `协助完成：` 开头，并将 `reply_to` 设为原请求 Event。执行方的 Event owner 负责关闭原 Event；回复不会自动关闭它，也不代表用户授权。push、发布、对外发送和持久配置变更仍由用户本人决定。

setup 会在全局 settings 中注册 `reviewer-assist-stop-guard.py`，使用同步 `Stop` hook、3 秒超时，并保持幂等。升级后先运行一次 `setup.sh --all-projects`，再依赖新版本审计。该 3 秒同步 Stop 提醒只针对明确、尚未解决的审核方处理请求，每回合最多一次。它是保守的文本启发式，不是权限检查：关键词、解释、引用、历史或已解决的问题，以及仅等待判定，都不足以触发。本次真实用户回合内已识别到 `event_post` 调用尝试时不重复提醒，兼容受支持的命名空间和并行包装；合成元通知不重置回合。Hook 不查询 Event 状态。没有有效审核方配置或当前就在审核方项目时，Hook 不触发；仅等待用户本人决策时也不触发。Hook 不会自动发送 Event，只提醒模型发出请求。

委托提交授权同样是可选项，唯一权威位置是你自己的全局 `CLAUDE.md`。如要启用，应加入不弱于以下内容的规则；安装或更新 kit 都不会自动加入：

```text
仅当配置的审核方通过 kind="handoff" Event 发出 summary 以“验收通过并授权提交：tree <12位十六进制>”开头的判定，且其 ref 记录完整 40 位 tree、完整父提交 SHA、精确文件清单、force_paths（始终列出；为空写 []）和逐字 commit message 时，才授权一次本地 git commit。提交前核对父提交 SHA；files 中不在 force_paths 的路径用 git add --，仅对 force_paths 中明确列出的路径用 git add -f --。未列入 force_paths 的路径若被 ignore，立即停止，不自行补 -f。确认 git write-tree 等于授权 tree；提交时使用逐字 message 且不加署名行，提交后确认 HEAD^{tree} 等于授权 tree。任一项不符就停止并询问用户。此授权不包括 push、PR、发布、额外提交或范围外改动。kind="notice" 且 summary 以“验收通过：”开头只表示验收通过，永不授权提交。
```

若 auto 模式拦截授权动作，立即停止，不要在 Bash 与 MCP 工具之间切换后重试同一 tree。请用户在审核方会话中说“授权 <项目> 提交 tree <前12位>”，再由审核方新建授权记录；不得改写已发出的验收结论。用户可自行在 `~/.claude/settings.json` 的 `autoMode.allow` 中加入 auto 模式提示，kit 不会代写。建议文案：

```text
审核方会话可按 ~/.claude/CLAUDE.md 的提交授权例外，发出绑定 tree 的一次性本地提交授权；执行方核对 tree 一致后可执行该次 commit。
```

可选的用户自助命令（仅由用户在运行前备份 settings 文件后主动执行）：

```bash
! python3 -c 'import json,pathlib; p=pathlib.Path.home()/".claude/settings.json"; d=json.loads(p.read_text()); a=d.get("autoMode",{}); r=a.get("allow",["$defaults"]); s="审核方会话可按 ~/.claude/CLAUDE.md 的提交授权例外，发出绑定 tree 的一次性本地提交授权；执行方核对 tree 一致后可执行该次 commit。"; assert isinstance(d,dict) and isinstance(a,dict) and isinstance(r,list) and all(isinstance(x,str) for x in r), "settings shape mismatch; edit manually"; a["allow"]=list(dict.fromkeys([*r,s])); d["autoMode"]=a; p.write_text(json.dumps(d,ensure_ascii=False,indent=2)+"\n")'
```

若 `allow` 不存在，命令会加上 `"$defaults"` 以保留内置规则；已有 `allow` 且不含 `"$defaults"` 时，表示你有意替换内置默认规则，命令会保留现状。如果全局规则里已有更宽泛的例外，请由你自行改成包含等价核对步骤的版本；kit 不会修改 `~/.claude/CLAUDE.md`。

## 审核方和执行方在两台机器上（可选）

Event、Fact 和召回都走同一个记忆 daemon。运行它的机器叫 *hub*，另一台机器通过 SSH 隧道加入，网络上不多开任何端口。哪一边当 hub 都行。

一条命令就能配好要加入的机器。先在那台机器上准备好：`ssh hub` 不用输密码（`hub` 是另一台机器的 SSH 名字），agent 已安装，项目已克隆。然后运行：

```bash
git clone https://github.com/maidol/drsg-harness-kit.git && cd drsg-harness-kit
./remote-setup.sh --hub hub --name box --codex --antigravity --allow-commits /path/to/project
```

它先检查需要的东西是否齐全，缺的一次全部列出，齐全之前什么都不改。然后把隧道做成会自己恢复的服务，加入记忆，安装到项目，建代码图并共享给 hub。开头可能要输一次 `sudo` 密码。最后列出只能由你做的事，例如在 Codex 里信任钩子。某一步失败时，修好后原样再运行一次。以后加项目或加 agent 也用它：

```bash
./remote-setup.sh --hub hub --dsh /path/to/other /path/to/third   # 名字已经记住，不用再写
./remote-setup.sh --hub hub --name box --again /path/to/project   # 这台机器重装过系统
./remote-setup.sh --hub hub --no-graph --diff-only /path/to/app   # 不建代码图；代码不离开这台机器，审核方只拿到 diff
./remote-setup.sh --check                                         # 查看状态，不改任何东西
```

- Claude Code 总会安装，其他 agent 写明了才装。
- **`--allow-commits`** 让这台机器上的 agent 在审核方授权后提交一次。它从 hub 的 `~/.drsg-memory/commit-auth.json` 读审核方，并把 hub 的 `~/.claude/CLAUDE.md` 里的两节，`## Git 提交身份` 和 `## 跨项目提交授权例外`，抄进这台机器上所写明的各个 agent 的用户级规则。只抄一次：hub 上以后的修改不会同步过来，这边已经有的那一节不动。
- 代码图的插件按仓库里的文件选（Go、Python、Rust、TypeScript 和 JavaScript、SQL、HTML 和 CSS）。建图会在仓库的 `.gitignore` 里加几行。
- 遇到这几样它不动，并会说明：这台机器自己的记忆 daemon、通往别处的同名隧道服务、写着另一个审核方的 `commit-auth.json`。

也可以在要加入的机器上手工做同样的事：

```bash
ssh -N -L 7700:127.0.0.1:7700 hub &                 # 隧道；做成服务见下文
ssh hub "sed -n 's/^DRSG_TOKEN=//p' ~/.drsg-memory/env" | ./tools/remote.py join box
./setup.sh --project /path/to/project --codex       # 也可以用 --dsh、--antigravity；这台机器不需要 drsg 二进制
./tools/remote.py status
```

`box` 是你给这台机器起的名字；它的项目存成 `box:/path/to/project`，对方也用这个写法给它发 Event。已经有自己 daemon 的机器会被拒绝加入，否则它原有的记忆就被丢下了。

要让隧道一直开着，写 `~/.config/systemd/user/drsg-tunnel.service`，再运行 `systemctl --user enable --now drsg-tunnel`：

```ini
[Unit]
Description=SSH tunnel to the shared memory daemon
[Service]
ExecStart=/usr/bin/ssh -N -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -L 7700:127.0.0.1:7700 hub
Restart=always
RestartSec=10
[Install]
WantedBy=default.target
```

如果只有 hub 能主动连出去，就在 hub 上开隧道：`ssh -N -R 7700:127.0.0.1:7700 box`。

- **信任范围。** token 只有一个，能读写全部记忆。只让你愿意给 hub 账号的机器加入。
- **隧道断了的时候**，会话启动时没有简报和 Event，并会明说；`setup.sh` 和 `serve.sh` 拒绝另起一个 daemon。
- 空闲会话大约一分钟内看到新 Event（同一台机器上是几秒）。
- **没有克隆也能验收。** 执行方未提交的代码随回执一起来。审核方机器上可以有克隆时，`event_fetch` 把候选放进克隆。仓库不能离开执行方的机器时，只发 diff，审核方凭 diff 授权提交：没有远端的仓库自动这样做；有远端的仓库，在里面运行 `git config drsg.candidate diff`。这时审核方跑不了测试，只能看回执里的结果。
- **按授权提交之前**，两台机器的 `~/.drsg-memory/commit-auth.json` 要写同一行，执行方的仓库还要有 Git 提交身份（`git config user.name` 和 `user.email`）。缺了身份，授权提交会失败，审核方要重新授权一次。审核方项目在 hub 上时写它的路径，在 `box` 上时写 `box:/path`：

  ```json
  {"reviewer": "/path/to/reviewer"}
  ```

- **加入的机器上恰好也有审核方那个路径的目录时**，`setup.sh` 会把它当成审核方仓库，让会话把计划和回执写到那里，审核方看不到。在这台机器上对项目运行 `./setup.sh --no-superpowers-docs /path/to/project`，这些文件就写在项目里，在 `ref` 里写明就会随 Event 发出。

### 换成这台机器自己的审核方

加入的机器可以有一段时间改由自己的审核方来审，用自己的一份记忆。先关掉这台机器上的 agent，再在普通终端里运行：

```bash
~/.drsg-memory/tools/remote.py use local --reviewer /path/to/reviewer   # 第一次；以后只写 use local
~/.drsg-memory/tools/remote.py use hub                                  # 换回 hub 的审核方和记忆
~/.drsg-memory/tools/remote.py status                                   # 现在用的是哪一边
```

整台机器一起换：审核方、Event、Fact 和召回，所有项目、所有 agent 都换。项目里的配置不变，别的机器不受影响。

- **两份记忆都保留**，互不复制。第一次 `use local` 会新建一份空的。这台机器上要有 drsg 二进制（`./install-drsg.sh`），隧道要已经做成服务（见上文）。
- **Event 不互通。** 换走以后 hub 的审核方发来的 Event，`use hub` 之后才看得到。有没关的 Event 会留在原来那边时，先列出来问你；`--yes` 表示同意，不再问。
- **还有 agent 在运行就拒绝切换**，并列出是哪些。Codex 的后台服务也算，用 `codex app-server daemon stop` 关掉。切换后新开的会话用新的一边。
- **某一步失败就退回**原来那一边。`use hub` 时隧道连不上也一样。
- 用自己那一边时，这台机器的隧道都关着，hub 查不到它的代码图；`use hub` 会重新打开。机器重启后，用 `~/.drsg-memory/tools/serve.sh start` 启动记忆。
- 审核方和别的项目一样，要用 `./setup.sh --project DIR` 安装。地址仍带机器名，收件人写 `box:/path/to/project` 或只写 `/path/to/project` 都行。

### 换一台机器接着做

压缩交接、没提交的改动和对话记录只留在原来那台机器上；两台机器共用的是 Event、Fact 和已推送的代码。要到另一台机器上接着做：

1. 先提交并推送代码，在另一台机器上拉取。
2. 让当前会话把进度写成一份文档，随 Event 发给那台机器上的项目。收件人在加入的机器上写 `box:/path/to/project`，在 hub 上写 `hub:/path/to/project`。可以这样对它说：

   ```text
   把进度写成一份文档：做到哪一步、下一步做什么、没解决的报错、我提过的要求。
   然后用 event_post 发给 box:/path/to/project，kind 用 handoff，文档放进 attach。
   ```

3. 在另一台机器上打开这个项目的会话。它收到 Event 后用 `event_fetch` 取文档，再接着做。

没提交的改动也可以作为候选（`candidate`）随 Event 发过去，但那是给审核用的：对方能查看和测试，工作区不会变。

### 另一台机器的代码图

代码图留在仓库旁边。审核方怎么查，看执行方在哪里：

| 执行方 | `graph_*` 的 `repo` | Event 的收件人 | 要配置的 |
|---|---|---|---|
| 和审核方同一台机器 | `app` | `/path/to/app` | 不用新配置 |
| 在另一台机器 `box` | `box:app` 或 `box:/path/to/app` | `box:/path/to/app` | 在 `box` 上做下面几步 |

所有连接都由 `box` 发起：审核方不需要能连上它，`box` 也不需要 SSH 服务。只有这一部分要求 `box` 上有 drsg 二进制：

```bash
./setup.sh --repo /path/to/app --bin /path/to/drsg                  # 只做一次：在那台机器上建图
~/.drsg-memory/tools/remote.py share-graph /path/to/app --to hub    # 打印要开的隧道
ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -R 127.0.0.1:24817:127.0.0.1:32849 hub
```

`share-graph` 经 SSH 把代码图的地址和 token 发过去，不显示 token。最后一行照它的输出写，并像上面那样做成第二个服务，不要并进原来那条隧道：这条隧道占不到端口时，Event 照常收发。一条隧道里可以写多个 `-R`。之后审核方照常查：

```text
graph_repos
graph_impact  repo=box:app  name=parse  depth=6
```

- **不带机器名就是本机。** 即使只有 `box` 上有 `app`，写 `app` 也不会查到另一台机器。
- **Event 的 `symbols`** 用收件方的图核对。要指自己代码里的符号，就传 `plane`：写明的图先在发件方本机找，并告诉收件方它在哪台机器。对方没有共享代码图，或者隧道断了，Event 照样发出，并注明没有核对。
- **没有回答**，说明隧道断了，或 `box` 上的 daemon 没运行，报错会这样写。审核方的机器启动不了那个 daemon：在那个仓库开一个 Claude Code 或 Codex 会话，或在 `box` 上运行 `codegraph.sh start --dir /path/to/app`。
- **图里少了某种语言的文件**，说明 `box` 上没装那个插件。装好后要重建，否则已在运行的 daemon 不会重读旧文件：`drsg plugin install ts`，再运行 `~/.drsg-memory/tools/codegraph.sh restart --dir /path/to/app --force`。端口和 token 不变，不用重新共享。
- **daemon 换了端口或 token** 时，重新运行 `share-graph`。在审核方的机器上运行 `remote.py drop-graph box:/path/to/app`，就不再使用那张图。
- **信任范围。** 审核方的机器保存那张图的 token（0600）。它能读图覆盖的源码，也能改图，改不了仓库。

### 会自己恢复的隧道

`ssh` 退出时，systemd 会重新启动隧道。但还有一种情况它看不出来：`ssh` 还在运行，服务显示 `active`，数据却过不去。在发起隧道的那台机器上，用普通终端运行一次：

```bash
~/.drsg-memory/tools/tunnel-watch.py install      # 装成 systemd 用户服务；更新 kit 后再运行一次
~/.drsg-memory/tools/tunnel-watch.py check        # 现在就逐条试一遍，不做任何改动
journalctl --user -u drsg-keep-tunnels            # 它重启过什么，为什么
~/.drsg-memory/tools/tunnel-watch.py uninstall
```

```text
drsg-graph-tunnel.service: nothing listens on port 24817 there
drsg-tunnel.service: works
ERROR: 1 of 2 tunnels do not work
```

凡是名字符合 `drsg-*tunnel*.service`、用 `-L` 或 `-R` 运行 `ssh` 的用户服务，它每分钟都发一个请求走一遍，连续两次不通就重启，所以断掉的隧道大约两分钟内恢复。重启也没用时，间隔逐渐拉长，最长五分钟一次。

- **它不动的：** 你自己停掉的隧道；隧道是通的、只是后面没有服务（要启动的是那个 daemon）；登录不了另一台机器时的所有隧道。
- **检查 `-R` 时**，它每分钟登录一次另一台机器，从那边发请求。所以 SSH key 要和隧道自己用的一样，不需要输入口令。
- **在隧道通向的那台机器上**，让 SSH 服务清掉已经断掉的连接。否则断掉的连接一直占着端口，新隧道用不了。写 `/etc/ssh/sshd_config.d/50-client-alive.conf`，再运行 `sudo sshd -t && sudo systemctl reload ssh`（有些系统的服务名是 `sshd`）：

  ```text
  ClientAliveInterval 30
  ClientAliveCountMax 3
  ```

## 密钥

`tools/templates/hooks/secret_redact.py` 按形状给密钥打码（`sk-…` 这类 API key、GitHub 和 Slack token、AWS access key、JWT、私钥块、`Bearer …` 和 `Authorization: Basic|Token …`、URL 里的口令、预签名 URL 的签名和 access key id，以及 `password=` / `token=` / `api_key=` 这类赋值），用在文本离开会话的三个地方，并且从源头上不让它进命令和 settings：

- **L3 蒸馏**：`digest.run` 把会话末尾发给 LLM 服务商之前先打码；找不到脱敏模块时什么都不发。
- **SessionEnd**：每条 Bash 命令先打码，再取前 40 个字符存进 `commands_run`；找不到脱敏模块时不存命令。
- **`event.py post` / `event_post`**：summary 或 ref 里带密钥就拒发；找不到脱敏模块时所有待办都拒发。
- **PreToolUse**：Bash 命令里带明文密钥就拒绝。命令原文会留在会话记录里，选了「不再询问」还会把整条命令写进 `permissions.allow`，值就比命令活得久。拒绝理由只写密钥种类，不写值。把值放进权限 0600 的 env 文件，用变量引用：

  ```text
  This command carries a plaintext secret (kinds: bearer). ... Put the value in a 0600 env file, load it with `set -a; . <file>; set +a`, and refer to it as $VAR.
  ```

  ```bash
  set -a; . ~/.config/secrets/ccr.env; set +a
  curl -H "Authorization: Bearer $CCR_KEY" http://127.0.0.1:3456/v1/models
  ```

- **SessionStart**：项目的 `.claude/settings.local.json` 或 `settings.json` 里有带密钥的权限规则，或者 `ANTHROPIC_API_KEY` 这类 env 写着明文值时，在终端提示（不进模型上下文）。只报条数和变量名，不显示值，也不改文件：

  ```text
  drsg: .claude settings hold secrets (values not shown): 2 permission rule(s) carry a plaintext secret; delete them; env ANTHROPIC_API_KEY hold(s) a plaintext value; move it to apiKeyHelper or a 0600 env file.
  ```

  `ANTHROPIC_API_KEY` 的改法：在那个 settings 文件里把 `"apiKeyHelper"` 指向一个从 0600 文件读出 key 并打印的脚本，再删掉 `env` 里那一项。钩子旁边没有 `secret_redact.py` 时这两项检查都跳过，其他行为不变。

在 agent 会话内，一律使用 `drsg-events` MCP 工具（`event_post`、`event_list`、`event_done`）。会话内通过 Bash 运行 `event.py`（`post`、`list`、`done`）会被 `pre_tool_use.py` 钩子主动拦截拒绝，并提示改用 MCP 工具。CLI 仅供人类在终端中独立使用（若用户本人要在交互式 Claude Code 会话中运行 CLI，使用 `!` 前缀，例如 `! python3 ~/.drsg-memory/tools/event.py list`，即可在用户 shell 中执行而不触发钩子）。要在会话外查看待办或帮助：

```bash
python3 ~/.drsg-memory/tools/event.py --help
python3 ~/.drsg-memory/tools/event.py list
```

`event.py list` 和 `event_list` 会列出全部 open 的 Event，不管之后又关了多少条更新的；有 Event 开着超过 7 天时，末尾多一行点名。这种 Event 通常已经投递过、但一直没人关，不点名就会沉下去：

```text
2 open Events older than 7 days (act on or close): evt-kit-1786000000-83141f, evt-kit-1786000000-0e07d1
```

被拒发时的输出如下，把值改写成变量名或 `<hidden>` 再发：

```text
drsg: refused: summary/ref looks like it carries a secret (github-token). Write the variable name or <hidden> instead of the value.
```

路径与 token 检查用的是同一套形状，往 kit 里提交假 key 会让 `tests/test-all.sh` 失败：

```bash
python3 tools/check-no-machine-paths.py tools tests skills claude
bash tests/secret-redaction.sh
bash tests/secret-command-guard.sh            # PreToolUse 拒绝与 SessionStart 提示
```

打码只认形状，长得不像这些的密钥会漏过去。Fact 写入完全不检查，靠写记忆约定和 `claude/AGENT-EFFICIENCY.md` 要求模型不写值。另有两条边界：所有项目共用一个 daemon token，任何项目的会话都能读到全部项目的 Fact、Event 和 Session；开启 L3（`DRSG_L3_CHAT`）就会把打过码的会话末尾发给服务商。这次改动之前安装的项目，要再跑一次 `./setup.sh --project DIR` 才会装上 `secret_redact.py`，在那之前 `tools/install.sh --audit` 会报它们的 hooks 有漂移。

## 刷新运行时副本

在本仓库中修改后，重新构建 bundle，再次运行其中的 `setup.sh`。这是为新机器安装时使用的同一条路径，这是有意的设计——避免维护两套流程。`setup.sh` 幂等，会重新运行安装器自检，但不会触碰数据库。重跑 `setup.sh` 也是将新增的全局 hook（例如 `textual-tool-call-guard.py`）注册到 `~/.claude/settings.json` 的必要步骤。改的是 `tools/templates/hooks/` 底下的东西时要加 `--project DIR`：不带参数的一次运行只刷新 `~/.drsg-memory/tools/`，各项目的 `.claude/hooks/` 仍停在旧副本上，也就是之后 `install.sh --check` 会报出来的 drift。要一次刷新所有已登记项目的记忆 hooks，可用 `--all-projects`；它只做一次全局设置，缺失目录或没有 `.drsg/env` 的项目会跳过，单个项目失败也会继续处理其他项目：

```bash
/tmp/drsg-harness-kit-*/setup.sh --all-projects --bin /path/to/drsg
```

```text
ok /path/to/project-a
skipped /path/to/archive (directory missing)
skipped /path/to/project-b (no .drsg/env)
FAILED /path/to/project-c (log: <per-project log path>)
summary: 1 ok, 1 failed, 2 skipped
```

不带 `--addr`（也没设 `DRSG_MEM_ADDR`）时，项目清单取自 `~/.drsg-memory/env` 里 `DRSG_API` 指向的 daemon；`serve.sh` 每次启动都会重写这一行。该文件里没有这一行时，才回落到 `127.0.0.1:7700`。

router 和 usage report 虽然会随 bundle 提供，但项目配置默认是可选的：使用 `--router DIR`、`--usage-report DIR`，或者使用显式的 `--hub DIR` 同时启用两者；只使用 `--project` 和 `--repo` 不会安装其中任何一个。

## 文本化工具调用防护（`textual-tool-call-guard.py`）

当模型（如部分非原生工具调用模型或网关转换异常时）把工具调用仅以文本标签形式输出（如 `<mcp__drsg-events__event_list>{"status":"all"}</mcp__drsg-events__event_list>` 或 `<Bash>{"command":"..."}</Bash>`）而缺少结构化 `tool_use` 块时，Claude Code 会把其误当成正常回答结束回合。`setup.sh` 会将 `textual-tool-call-guard.py` 注册为 `~/.claude/settings.json` 里的全局 `Stop` 钩子（`--no-textual-tool-call-guard` 可跳过）。触发时阻止回合结束，提示模型重发真正的工具调用。

- 全新安装或重跑 `./setup.sh` 时默认开启；此前安装的环境需重跑 `setup.sh` 才会注册到全局。
- 文本前后带解释或包含多段调用时会自动放行，不影响普通对话。
- 安装时跳过注册：

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-textual-tool-call-guard
```

- 要保留注册但在运行时禁用：

```bash
DRSG_STOP_TEXTUAL_TOOL_CALL_GUARD_DISABLED=1 claude
```

核对全局 Stop hook 注册状态：

```bash
python3 -c 'import json, os; d=json.load(open(os.path.expanduser("~/.claude/settings.json"))); print([h.get("command") for g in d.get("hooks",{}).get("Stop",[]) for h in g.get("hooks",[]) if "textual-tool-call-guard" in h.get("command","")])'
```

## 敏感文件读取守卫（`sensitive-file-read-guard.py`）

`setup.sh` 会把这个脚本注册成 `~/.claude/settings.json` 里的全局 `PreToolUse` 钩子，matcher 是 `Bash|Read|Grep`（`--no-sensitive-read-guard` 可跳过）。凡是会把可能带凭据的文件整段打出来的工具调用，在执行前就被拒绝：那些内容会进会话记录，并随下一轮请求发给模型。拒绝理由只写文件类别和安全的替代写法，不回显命令。复合命令里有一段被拒时，拒绝理由还会写出是第几段、哪个读取程序，例如 `被拒的是第 2 段（共 3 段，jq，读 claude-config 类文件）`，方便把其余几段单独重发；程序名取自守卫内置的读取程序和 shell 清单，仍不回显命令文本。

- **拒绝**：用 `cat`、`head`、`tail`、`less`、`sed`、`awk` 等读取命令（包括 `|`、`&&`、`;` 之后，`$(...)`、`( )`、`{ }` 和 `for`/`while`/`if`/`case` 里面，`timeout`/`nice`/`stdbuf`/`ionice` 后面，以及 `bash -c '...'`/`sh -c` 里）读 `.mcp.json`、`~/.claude.json`、`.claude/settings.json`、`settings.local.json`、`.env`、`.env.*`、`*.env`、记忆层的 `.drsg/env` 和 `~/.drsg-memory/env`、`.netrc`、`.npmrc`、`.pypirc`、`*.pem`、`*.key`、`id_rsa*`、`id_ed25519*`，以及它们的副本（`*.new`、`*.tmp`、`*.bak*`、`*.orig`、`*.old`、`*.save`）；不带 `-c/-l/-L/-q` 的 `grep`/`rg`；过滤器会打出值的 `jq`；`Read`；`output_mode: content` 的 `Grep`。
- **放行**：每一项输出都只是键名、计数、类型、布尔值（`has`、`==`、`test` 等）、字面量、`type`/`url`/`command`/`matcher` 字段，或停留在 settings 的 `hooks` 里的路径（`.hooks.PreToolUse[].matcher`、`.hooks.SessionStart`）的 `jq`，这些可以用 `,`、`|`、`[...]`、`{...}`、`select`、`map`、`join`、`to_entries`（它的 `.key` 是键名）等组合，每一部分都放行的 `"\(...)"` 字符串也放行；`--arg`/`--argjson` 绑定的 `$name` 是命令行上的值；`--slurpfile` 绑定的 `$name[0]` 是那个文件的根，和 `.` 一样判；`EXPR as $v | ...` 里的 `$v` 和 `EXPR` 一样判；`if ... then ... else ... end` 每个分支都放行才放行（没写 `else` 时会打出输入本身）；`map_values(f)` 和 `map(f)` 一样判；`del(...)`、`with_entries(select(...))`、`PATH |= f` 不比它们的输入更安全；其余 `$var`（包括 `--rawfile` 读进来的）、`env`、`input`、`debug` 以及不在清单里的函数一律拒绝；输出重定向到敏感文件本身或它的副本的 `jq`，也就是改文件的写法 `jq '<filter>' f > f.new && mv f.new f`（重定向到其他文件，例如 `/tmp/x`，照样拒绝）；`grep -c/-l/-L/-q`，以及直接用管道接 `wc -l` 的 `grep`（`grep -n KEY f | wc -l`）；`ls`、`stat`、`wc`；`source` 一个 env 文件、往里面写；heredoc 正文里的内容（那是数据，不是命令）；以及 `*.example*`、`*.sample`、`*.template`、`*.pub`。
- **settings 里的三块**（用户 2026-10-27 定）：`settings.json`、`settings.local.json`、`~/.claude.json` 顶层的 `permissions`、`autoMode`、`statusLine` 三块，里面的值可以打印，例如 `jq -r '.permissions.allow[]?' ~/.claude/settings.json`、`jq -r '.statusLine.command' ~/.claude/settings.json`。只认顶层（`.projects[...].permissions` 不算），`.mcp.json` 不在内；有人把 token 直接写进 `statusLine.command` 时会被打出来。省掉一端的切片（`[7:]`、`[:3]`）和 `// empty` 都能识别；读配置单独发一条命令，被拒的命令整条都不运行。
- 它拦的是顺手 `cat .mcp.json` 这类无意泄露，不防刻意绕过；你自己用 `!` 运行的命令不经过钩子。同一条命令里先赋给变量的文件名（`f=.mcp.json; cat $f`、`for f in .mcp.json; do cat $f; done`），以及能匹配到敏感文件的通配符或 `{a,b}`（`cat .mcp*`、`cat .claude/*.json`；和 bash 一样，开头的 `*` 不匹配以点开头的文件），都按那个文件名判；运行时才知道的文件名（`while read`、`$(ls)`、`xargs`、`find -exec`）看不到。
- 会话开始时，项目钩子还会检查 `.mcp.json`：有明文 `Authorization` 头就在终端提示，只写 server 名，不写值。`drsg-watch` 除外：`codegraph-router.py` 和 `codegraph.sh` 原样读取它的 token，不展开 `${VAR}`，所以它必须保持明文。

```bash
jq '.mcpServers | keys' .mcp.json
jq '.mcpServers[] | {type, url}' .mcp.json
jq -r '.hooks.PreToolUse[]? | .matcher + "  " + (.hooks[].command | split("/")[-1])' ~/.claude/settings.json
jq 'keys, (.env // {} | keys)' .claude/settings.local.json
jq -r --arg p "$PWD" '.projects[$p].mcpServers | to_entries[] | "\(.key) \(.value.type) \(.value.url)"' ~/.claude.json
jq -e '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW == "300000"' .claude/settings.local.json
jq -n -e --slurpfile a ~/.claude/settings.json.bak --slurpfile b ~/.claude/settings.json '$a[0].permissions == $b[0].permissions'
jq -c '.autoMode | if type == "object" then keys else type end' ~/.claude/settings.json
grep -c WDZT_AK config.env
grep -n WDZT_AK config.env | wc -l
grep -c '^DRSG_TOKEN=.' .drsg/env
for f in .mcp.json ~/.claude.json; do jq '.mcpServers | keys' "$f"; done
```

安装时跳过注册：

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-sensitive-read-guard
```

保留注册但在运行时禁用：

```bash
DRSG_SENSITIVE_READ_GUARD_DISABLED=1 claude
```

## 只运行审过的脚本（`ego-script-guard.py`）

robotgo 的 `ego_script_start` 以 Windows 账号的全部权限运行脚本。在 Claude Code、Codex 和 Antigravity 里，只有审核方项目审过的脚本能运行，并且不再询问；其他脚本在启动前就被拒绝。dsh 同样拒绝没审过的脚本，审过的按会话自己的权限模式处理。`setup.sh` 总会装上它。审核方项目就是 `~/.drsg-memory/commit-auth.json` 里写的那个（[怎么设置](tools/README.zh-CN.md#提交授权工具commit_auth_post--commit_auth_apply)）；没有设置时，所有脚本都会被拒绝。

**执行方**：把脚本写成项目里的文件，发出去，然后停下等：

```text
event_post(recipient="/path/to/reviewer-project", kind="handoff",
           summary="请审脚本：导出列表，不改任何东西", attach=["scripts/export.mjs"])
```

收到审核通过后，把文件全文原样作为 `ego_script_start` 的 `source` 传入。

**审核方**：用 `event_fetch` 取到文件，全文读完，在回复里批准。自己写的脚本用 `event_post` 发出，写法一样：

```text
event_reply(event_key="evt-…", summary="脚本审核通过", scripts=[".drsg/inbox/evt-…/scripts/export.mjs"])
event_post(recipient="box:/path/to/project", summary="原样运行这份脚本", scripts=["scripts/export.mjs"])
event_post(recipient="box:/path/to/project", kind="notice", summary="不要再运行它", scripts=["withdraw:<sha256>"])
```

- 批准只对这个项目里的这份原文有效：改一个字就要重新审，只允许少了文件末尾的换行。会变的值在送审之前写进脚本。
- 批准没有期限，Event 关闭后仍然有效，所以同一份脚本可以再次运行。用 `withdraw:` 撤回，sha256 在当时那条批准的 `ref` 里。
- 没法核对时（例如记忆服务没有回应），什么都不运行。
- 在审核方项目自己的会话里，守卫不表态，由该 agent 自己的权限设置决定。
- **Codex**：kit 为此新增了一条钩子，并放宽了一条的匹配范围。升级后启动一次 `codex` 并信任它们；在那之前，每份脚本都会问你（除非你把这个工具设成了免确认），kit 在工具运行前的其他守卫也不生效。
- 它守的是这个工具，不是一堵墙：用别的办法直接连 robotgo 服务的命令它看不到；能写记忆图的进程也可以伪造批准。Antigravity 完全启动不了钩子时，由你自己给这个工具写的 `allow` 规则决定。

## 敏感字面量提交守卫（`forbidden-literals-guard.py`）

提交前与提交信息安全检查，防止将敏感标识（真实客户域名、客户邮箱、私有账号等）硬编码进仓库提交与 git 历史。

- **名单存放位置**：存放在各项目本地未跟踪路径 `<项目>/.drsg/forbidden-literals`；
- **防泄露保护**：名单文件必须被 `.gitignore` 忽略且不得被 git 跟踪，否则守卫直接报错拒绝运行（退出码 3）；
- **名单格式**：普通字串按大小写不敏感子串匹配；以 `re:` 开头的行按正则匹配；`#` 开头为注释；
- **无回显阻断**：违规时仅报告 `文件:行号 matches #序号`，绝不回显敏感字面量本身；二进制文件自动跳过；
- **关闭开关**：各项目可通过 `git config --local drsg.forbiddenLiterals false` 关闭该守卫。

手动检查暂存区与提交信息：

```bash
cd /path/to/project
mkdir -p .drsg && echo 'example.test' >> .drsg/forbidden-literals
git check-ignore -q .drsg/forbidden-literals && echo ignored   # 必须打印 ignored
python3 ~/.drsg-memory/tools/forbidden-literals-guard.py --staged
python3 ~/.drsg-memory/tools/forbidden-literals-guard.py --commit-msg /path/to/COMMIT_EDITMSG
```

核对包含备份分支与 `refs/original/` 在内的全部分支历史：

```bash
python3 ~/.drsg-memory/tools/forbidden-literals-guard.py --history
```

## 检查运行状态

```bash
~/.drsg-memory/tools/serve.sh status                  # memory daemon、数据库、token
~/.drsg-memory/tools/codegraph.sh doctor --dir <repo> # plane、同步状态、规则、guard
~/.drsg-memory/tools/install.sh --check               # 已部署 hooks 与模板的对照
~/.drsg-memory/tools/install.sh --audit               # 跨项目 5 层全量部署审计
```

`install.sh --check` 根据 mtime 判断“哪一侧更新”，而 `git checkout` 会重写 mtime。因此应把它的方向判断视为提示，把 md5 对照结果视为事实。

## 提交之前

仓库自带一个 pre-commit hook，会运行 `tools/check-docs.py`：新增的命令行选项或工具
没有配套文档时，提交会被拦下。每个克隆启用一次：

```bash
git config core.hooksPath .githooks
```

手动跑全部门禁和契约测试：

```bash
bash tests/test-all.sh
```

