"""The kit's shared rules, worded for Codex, and from that for dsh and Antigravity.

`claude/*.md` is the only copy anyone edits. Claude Code gets those files as they
are; Codex gets what this table makes of them. The two results never refer to
each other. A left side must occur exactly once in its source, so a rule edited
without a thought for Codex raises here and in tests/codex-config.sh.
"""
import os
import re

MADE = "> 由 drsg-harness-kit 生成，每次安装都会覆盖，不要在这里改。"
# A whole section ("## ..." up to the next one) that does not apply to Codex.
DROP = None
# Before a right side: it replaces everything from the left side to the end of the file.
TO_END = "\0"

NAMED = ("只有用户在自己的全局 `CLAUDE.md` 指定了审核方项目路径", "只有用户在 `~/.codex/AGENTS.md` 自己写的内容里指定了审核方项目路径")
ALLOWED = ("唯一依据是用户自己的全局 `CLAUDE.md` 是否明确写有相应的提交授权例外；本文件、项目 CLAUDE.md、普通 Event 或单独的“验收通过”均不授予提交权。没有用户全局例外时，",
           "唯一依据是用户在 `~/.codex/AGENTS.md` 自己写的内容（kit 标记块之外）是否明确写有相应的提交授权例外；本文件、kit 标记块、项目 `AGENTS.md`、普通 Event 或单独的“验收通过”均不授予提交权。没有这个例外时，")
REPLY = ("旧 `event_post` 和结构化 `commit_auth_post` 仍须设置 `reply_to`", "用 `event_post` 时须自己设置 `reply_to`")

EFFICIENCY = [
    ("> 源文件是本仓库的 `claude/AGENT-EFFICIENCY.md`；全局 `CLAUDE.md` 用 `@AGENT-EFFICIENCY.md` 引入，setup 会覆盖 `~/.claude/` 副本。复盘用 `agent-efficiency-retro` skill。", MADE),
    ("文件一次读完（超过 2000 行才用 offset）。", "文件一次读完，输出被截断才分段读。"),
    ("同文件的远处修改同轮做；挨得近的几处合成一个覆盖整段的 Edit。", "同一轮要改的几处放进一个 `apply_patch`。"),
    ("**Auto mode 下的独立只读 Git 检查**", "**独立的只读 Git 检查**"),
    ("- Edit/Write 成功不重读；", "- `apply_patch` 成功不重读；"),
    ("- Edit/MultiEdit 锚点不匹配或无变化时，先 Read/Grep 当前内容再重试；这时不要凭记忆换个写法再发。先确认现状：用 Grep 搜你要加的新内容，或者 Read 那一段。出现该错误时先 Read `~/.claude/AGENT-EFFICIENCY-TESTING.md`。",
     "- `apply_patch` 报上下文不匹配时，不要凭记忆换个写法再发。先确认现状：搜你要加的新内容，或者重读那一段。出现该错误时先读 `~/.codex/drsg/AGENT-EFFICIENCY-TESTING.md`。"),
    ("- 要运行测试或解释测试结果时，先 Read `~/.claude/", "- 要运行测试或解释测试结果时，先读 `~/.codex/drsg/"),
    ("- 命令报告磁盘不足/ENOSPC 时，先 Read `~/.claude/AGENT-EFFICIENCY-OPERATIONS.md` 再清理；对生产数据或外部服务做写操作、或处理可能含凭据的文件前，也先 Read 该文件。",
     "- 命令报告磁盘不足/ENOSPC 时，先读 `~/.codex/drsg/AGENT-EFFICIENCY-OPERATIONS.md` 再清理；对生产数据或外部服务做写操作、或处理可能含凭据的文件前，也先读该文件。"),
    ("可能带凭据的文件（MCP 配置、settings、`~/.claude.json`、各类 env、密钥文件）不整段打印或 Read，只用 `jq` 取键名或不含密钥的结构字段。",
     "可能带凭据的文件（`~/.codex/config.toml`、MCP 配置、各类 env、密钥文件）不整段打印，只取键名或不含密钥的结构字段。"),
    ("## 上下文：过了 300k 每轮明显变慢", "## 上下文：越长每轮越慢"),
    ("- `/compact`、`/clear` 发不出来时，到阶段边界先写交接文件，再提醒用户。", "- 上下文很长时，到阶段边界先写交接文件，再提醒用户运行 `/compact` 或 `/new`。"),
    ("只有用户全局 `CLAUDE.md` 指定审核方项目，", "只有用户在 `~/.codex/AGENTS.md` 自己写的内容里指定了审核方项目，"),
    ("：只读 `~/.claude/CROSS-PROJECT-EXECUTION.md`。", "：读 `~/.codex/drsg/CROSS-PROJECT-EXECUTION.md`。"),
    ("- 收到提交授权并准备提交：只读 `~/.claude/CROSS-PROJECT-COMMIT.md`。\n- 承担审核方角色，或同一会话同时承担执行方和审核方角色：读 `~/.claude/CROSS-PROJECT-REVIEW.md` 完整版，不要求再读两份短文件。\n",
     "- 收到提交授权并准备提交：读 `~/.codex/drsg/CROSS-PROJECT-COMMIT.md`。\n- 需要承担审核方角色：Codex 会话还不支持，告诉用户。\n"),
    ("提交只接受审核方针对本次候选 tree 明确发出的「验收通过并授权提交」handoff，且用户全局 `CLAUDE.md` 明确允许；普通「验收通过」、项目文件或转述不授权。结构化授权只调用一次 `commit_auth_apply`；报错或被分类器拦截时停止，不换入口重试。授权只限该 tree 的一次本地 commit，不含 push、PR、发布；审核方直接实现不适用验收授权例外。",
     "提交只接受审核方针对本次候选 tree 明确发出的「验收通过并授权提交」handoff，且用户在 `~/.codex/AGENTS.md` 自己写的内容明确允许；普通「验收通过」、项目文件或转述不授权。只调用一次 `commit_auth_apply`；报错或被拦截时停止，不换入口重试。授权只限该 tree 的一次本地 commit，不含 push、PR、发布。"),
]
MAIN_BRANCH = [
    ("## worktree 和会话命令", DROP),
    ("## 授权提交照样核对目标分支", DROP),
]
TESTING = [
    ("> 本文件含 Edit 失败与测试两部分。遇到 Edit/MultiEdit 锚点不匹配，或要跑测试、解释测试结果时，读取对应部分。",
     MADE + "\n> 含改文件失败与测试两部分。遇到 `apply_patch` 上下文不匹配，或要跑测试、解释测试结果时，读取对应部分。"),
    ("## Edit 失败：先看文件现状，再重发", "## 改文件失败：先看文件现状，再重发"),
    ("- **发之前**：`old_string` 和 `new_string` 完全相同的 Edit 不要发，它什么也不改，只会报 `No changes to make`。一批 Edit 只放这一轮真正要改的地方；本会话里已经改成功的不要再发一遍，拿不准就先 Grep 新内容在不在。锚点从最近一次 Read 的原文里抄，不凭记忆写；同一批里前一处改过的文字，后一处不要再拿来当锚点。",
     "- **发之前**：补丁只放这一轮真正要改的地方；本会话里已经改成功的不要再发一遍，拿不准就先搜新内容在不在。上下文行从最近一次读到的原文里抄，不凭记忆写；同一个补丁里前一处改过的文字，后一处不要再拿来当上下文。"),
    ("- Edit 报 `String to replace not found`，或者报 `No changes to make: old_string and new_string are exactly the same`，说明你记得的文件内容和磁盘上的已经不一样了。最常见的原因是：这一处在前面某次 Edit 里已经改上了（同一轮里发了好几处 Edit，有的成功了）。",
     "- 报 `apply_patch verification failed`、`Failed to find expected lines` 或 `Failed to find context`，说明你记得的文件内容和磁盘上的已经不一样了。常见的原因是：这一处前面已经改上了。"),
    ("先确认现状：用 Grep 搜你要加的新内容，或者 Read 那一段。新内容已经在了，这一处就算完成，跳过；不在，就照 Read 到的原文重新取锚点。\n- 报 `No changes to make`，一律说明文件已经是目标的样子，直接跳过，不要重发。\n- 同一个文件连续两次 Edit 失败，必须先 Read 这个文件，再动手。\n- 这和「Edit 成功就不要重读」不冲突：成功了不读，失败了必须读。\n- **锚点取短**：`old_string` 取能唯一定位的最短片段，一般一两行、80 个字符以内；缩进从 Read 结果里逐字复制（行号后那个制表符之后才是原文）。\n- **文件里嵌着另一种语言时，不做细粒度 Edit**：",
     "先确认现状：搜你要加的新内容，或者重读那一段。新内容已经在了，这一处就算完成，跳过；不在，就照读到的原文重新取上下文。\n- 同一个文件连续两次失败，必须先重读这个文件，再动手。\n- 这和「改成功就不要重读」不冲突：成功了不读，失败了必须读。\n- **上下文取短**：取能唯一定位的几行；缩进从原文逐字复制。\n- **文件里嵌着另一种语言时，不做细粒度修改**："),
    ("会被判成绕过（`[Auto-Mode Bypass]`），", "会被判成绕过，"),
]
OPERATIONS = [
    ("> 命令报告磁盘不足/ENOSPC、", MADE + "\n> 命令报告磁盘不足/ENOSPC、"),
    ("凡是可能带凭据的文件（MCP 配置、settings、`~/.claude.json`、各类 env、密钥文件，不限于这几种）都不整段打印或 Read：看结构用 `jq` 只取键名",
     "凡是可能带凭据的文件（`~/.codex/config.toml`、MCP 配置、各类 env、密钥文件，不限于这几种）都不整段打印：JSON 用 `jq` 只取键名"),
    ("改 settings、`~/.claude.json` 用 `jq '<filter>' f > f.new && mv f.new f`，或写成脚本请用户用 `!` 运行。",
     "改 JSON 配置用 `jq '<filter>' f > f.new && mv f.new f`；改 `~/.codex/config.toml` 写成脚本，请用户用 `!` 运行。"),
]
EXECUTION = [
    ("> 审核方专用规则见完整版「入口与职责」「授权提交判定与时机」「Event 交接材料」各节。",
     MADE + "\n> 只有用 `codex --no-daemon` 启动的会话能接和关闭 Event；其他 Codex 会话只能看、发、回复，下文要求关闭或 `event_done` 的地方，改为告诉用户哪一条该关。"),
    NAMED,
    ALLOWED,
    ("通过 `drsg-event-post` 跨项目交接", "通过 `event_post` 跨项目交接"),
    REPLY,
]
COMMIT = [
    ("> 审核方的授权提交判定规则见完整版「授权提交判定与时机」一节。", MADE),
    NAMED,
    ALLOWED,
    REPLY,
    ("- 分类器拦截授权动作后立即停止，不换工具重试、不在 Event 中转述授权；请用户在**审核方会话**针对具体 tree 亲自授权，再用 Write 新建授权文件。\n- 同一 tree 的 Bash `git commit` 被拦截后，不得改用任何授权 MCP 工具重试；授权工具调用被拦截后，也不得改用 Bash `git commit`。两种入口互不作为绕过另一种入口的后备方案。",
     "- 授权动作被拦截后立即停止，不换工具重试、不在 Event 中转述授权；告诉用户，由用户决定。\n- 同一 tree 的 `git commit` 被拦截后，不得改用 `commit_auth_apply`；`commit_auth_apply` 被拦截或报错后，也不得改用 `git commit`。"),
    ("工具会做完下面手动流程的全部核对再提交，", "工具会核对分支、父提交、文件清单和 tree 再提交，"),
    ("不改用 Bash 手动提交。", "不改用 `git commit`。"),
    ("- 授权写在 `ref` 文档里、没有结构化字段时，照下面的手动流程做。",
     "- 授权写在 `ref` 文档里、没有结构化字段时不提交：告诉用户，并请审核方改发结构化授权。"),
    ("### 获得授权后的唯一提交核对流程", "### 计算候选 tree"),
    ("""index_dir=$(mktemp -d)
index="$index_dir/index"  # 新路径，不要先创建空文件
GIT_INDEX_FILE="$index" git read-tree HEAD
GIT_INDEX_FILE="$index" git add -- <files 去掉 force_paths 之后的路径>
# 仅当 force_paths 非空时运行：
GIT_INDEX_FILE="$index" git add -f -- <force_paths>
GIT_INDEX_FILE="$index" git write-tree
""", """(
  # 沙箱里 .git 只读，所以索引和新对象都写到临时目录
  scratch=$(mktemp -d); mkdir "$scratch/objects"
  export GIT_ALTERNATE_OBJECT_DIRECTORIES="$(git rev-parse --path-format=absolute --git-path objects)"
  export GIT_OBJECT_DIRECTORY="$scratch/objects" GIT_INDEX_FILE="$scratch/index"
  git read-tree HEAD
  git add -- <files 去掉 force_paths 之后的路径>
  # 仅当 force_paths 非空时运行：
  git add -f -- <force_paths>
  git write-tree
)
"""),
    ("报告输出的完整 tree 与父提交 SHA。只有收到符合上述格式的授权 handoff，", TO_END +
     """报告输出的完整 tree 与父提交 SHA。`force_paths` 为空时不运行 `git add -f`；`force_paths` 以外的路径若被 ignore，普通 `git add` 报错后立即停止，不自行补 `-f`。

### 提交之后

授权仅限这一棵 tree 的一次本地提交，不包括 push、PR、发布、额外提交或范围外改动。提交成功后向审核方项目发 `kind="notice"`，报告 commit SHA 与 `HEAD^{tree}`，再用 `event_done` 关闭收到的授权 Event；回执由审核方核验并关闭。工具报告提交已留在本地但核对不符时，不 reset、不 amend，把原文告诉用户。"""),
]
ARCHIVE = [
    ("写这些归档文件用 Write/Edit，不用 Bash 的 heredoc 或重定向。带审核方仓库路径的 Bash 命令单独发一条",
     "写这些归档文件用 `apply_patch`，不用 shell 的 heredoc 或重定向。带审核方仓库路径的 shell 命令单独发一条"),
]
GRAPH = [
    ("<!-- rules=@RULES_VERSION@ — regenerate with `@CTL@ rules --dir @REPO@` -->",
     "<!-- regenerate with `setup.sh --project @REPO@` -->"),
    ("""This repository is folded into the **`@PLANE@`** plane, re-folded on every
commit, and served by the `drsg-watch` MCP tools on `http://@ADDR@/mcp`. It
models: @LABELS@. For its current size and the commit it is synced up to, ask
`describe_plane` or run""",
     """This repository has a code graph, re-folded on every commit and served by the
`graph_*` tools of the `codegraph` MCP server. For what it models, its current
size and the commit it is synced up to, ask `describe_plane` or run"""),
    ("""**Every call must pass `plane: "@PLANE@"`.** The tools default to `startup`,
which is an empty plane, and its answer — `no symbol matches` — is
indistinguishable from the graph genuinely not knowing. In the first audit of
this setup, plane addressing accounted for 6 of the 8 empty answers; only 2
were real gaps.""",
     """**Every call must pass `repo: "@NAME@"`.** That also picks the plane, so never
look for one to pass. `graph_repos` lists the other repositories that can be
asked the same way."""),
    ("Naming a file sends the answer to `Read`; naming a symbol goes to\nthe graph.",
     "Naming a file means reading the file; naming a symbol goes to\nthe graph."),
]
# What dsh gets differs from the Codex wording only here.
DSH = {
    "MAIN-BRANCH-WORKFLOW.md": [],
    "AGENT-EFFICIENCY.md": [
        ("可能带凭据的文件（`~/.codex/config.toml`、", "可能带凭据的文件（`~/.codex/.credentials.yaml`、`~/.codex/cordis.patch.yml`、"),
        ("再提醒用户运行 `/compact` 或 `/new`。", "再提醒用户运行 `/compact` 或新开会话。"),
        ("Codex 会话还不支持", "dsh 会话还不支持"),
    ],
    "AGENT-EFFICIENCY-TESTING.md": [
        ("- 报 `apply_patch verification failed`、`Failed to find expected lines` 或 `Failed to find context`，说明",
         "- `apply_patch` 报 `does not match`，或 `edit` 报找不到 `old_string`，说明"),
    ],
    "AGENT-EFFICIENCY-OPERATIONS.md": [
        ("凡是可能带凭据的文件（`~/.codex/config.toml`、", "凡是可能带凭据的文件（`~/.codex/.credentials.yaml`、`~/.codex/cordis.patch.yml`、"),
        ("改 `~/.codex/config.toml` 写成脚本，请用户用 `!` 运行。", "改 `~/.codex/cordis.patch.yml` 写成脚本，请用户自己在终端运行。"),
    ],
    "CROSS-PROJECT-EXECUTION.md": [
        ("只有用 `codex --no-daemon` 启动的会话能接和关闭 Event；其他 Codex 会话只能看、发、回复，下文要求关闭或 `event_done` 的地方，改为告诉用户哪一条该关。",
         "只有负责这条车道的 `dsh web` 会话处理和关闭它的 Event；`dsh headless` 和子 agent 没有 Event 工具。"),
    ],
    "CROSS-PROJECT-COMMIT.md": [
        ("# 沙箱里 .git 只读，所以索引和新对象都写到临时目录", "# 索引和新对象都写到临时目录，不动仓库"),
    ],
}
# The same for Antigravity.
AGY = {
    "MAIN-BRANCH-WORKFLOW.md": [],
    "AGENT-EFFICIENCY.md": [
        ("同一轮要改的几处放进一个 `apply_patch`。", "同一个文件同一轮要改的几处放进一个 `edit_file`（用 `Edits`）。"),
        ("- `apply_patch` 成功不重读；", "- `edit_file` 成功不重读；"),
        ("- `apply_patch` 报上下文不匹配时，", "- `edit_file` 报找不到 `Target` 时，"),
        ("可能带凭据的文件（`~/.codex/config.toml`、MCP 配置、", "可能带凭据的文件（`~/.codex` 下的登录文件、`mcp_config.json`、"),
        ("再提醒用户运行 `/compact` 或 `/new`。", "再提醒用户运行 `/compact` 或新开会话。"),
        ("Codex 会话还不支持", "Antigravity 会话还不支持"),
    ],
    "AGENT-EFFICIENCY-TESTING.md": [
        ("遇到 `apply_patch` 上下文不匹配，", "遇到 `edit_file` 找不到 `Target`，"),
        ("- **发之前**：补丁只放", "- **发之前**：一次 `edit_file` 只放"),
        ("上下文行从最近一次读到的原文里抄，不凭记忆写；同一个补丁里前一处改过的文字，后一处不要再拿来当上下文。",
         "`Target` 从最近一次读到的原文里抄，不凭记忆写；同一次修改里前一处改过的文字，后一处不要再拿来当 `Target`。"),
        ("- 报 `apply_patch verification failed`、`Failed to find expected lines` 或 `Failed to find context`，说明",
         "- `edit_file` 报找不到 `Target`，说明"),
    ],
    "AGENT-EFFICIENCY-OPERATIONS.md": [
        ("凡是可能带凭据的文件（`~/.codex/config.toml`、MCP 配置、", "凡是可能带凭据的文件（`~/.codex` 下的登录文件、`mcp_config.json`、"),
        ("改 `~/.codex/config.toml` 写成脚本，请用户用 `!` 运行。", "改 `mcp_config.json` 写成脚本，请用户用 `!` 运行。"),
    ],
    "CROSS-PROJECT-EXECUTION.md": [
        ("只有用 `codex --no-daemon` 启动的会话能接和关闭 Event；其他 Codex 会话只能看、发、回复，下文要求关闭或 `event_done` 的地方，改为告诉用户哪一条该关。",
         "只有用 `agy --no-server` 启动的会话能接和关闭 Event；其他 Antigravity 会话只能看、发、回复，下文要求关闭或 `event_done` 的地方，改为告诉用户哪一条该关。"),
    ],
    "CROSS-PROJECT-COMMIT.md": [
        ("# 沙箱里 .git 只读，所以索引和新对象都写到临时目录", "# 索引和新对象都写到临时目录，不动仓库"),
    ],
}
VERBS = re.compile(r"`(context|impact|trace|describe|snippet|grep|describe_plane|cypher)`")
INLINE = {"MAIN-BRANCH-WORKFLOW.md": MAIN_BRANCH, "AGENT-EFFICIENCY.md": EFFICIENCY}
FILES = {"AGENT-EFFICIENCY-TESTING.md": TESTING, "AGENT-EFFICIENCY-OPERATIONS.md": OPERATIONS,
         "CROSS-PROJECT-EXECUTION.md": EXECUTION, "CROSS-PROJECT-COMMIT.md": COMMIT}


def reword(text, table, name, agent="Codex"):
    for old, new in table:
        if text.count(old) != 1:
            raise ValueError("%s has %d of %r, so its %s wording is out of date" % (name, text.count(old), old[:40], agent))
        if new is DROP:
            start = text.index(old)
            after = re.compile(r"^## ", re.M).search(text, start + len(old))
            text = text[:start] + (text[after.start():] if after else "")
        elif new.startswith(TO_END):
            text = text[:text.index(old)] + new[len(TO_END):]
        else:
            text = text.replace(old, new)
    return text.strip() + "\n"


def graph(template, project, ctl):
    """The code graph block for `project`, with the names the `codegraph` server uses."""
    text = VERBS.sub(r"`graph_\1`", reword(template, GRAPH, "codegraph-rules.md").strip())
    for marker, value in (("@BEGIN@", "<!-- drsg-codegraph:begin -->"), ("@END@", "<!-- drsg-codegraph:end -->"),
                          ("@CTL@", ctl), ("@REPO@", project), ("@NAME@", os.path.basename(project))):
        text = text.replace(marker, value)
    return text


def rule(source, name, home="~/.codex", agent="codex"):
    """The wording of `name` for `agent`, from the directory `source`; paths in it use `home`."""
    try:
        with open(os.path.join(source, name), encoding="utf-8") as stream:
            text = stream.read()
    except FileNotFoundError:
        raise ValueError("%s is missing from %s; run setup.sh" % (name, source)) from None
    text = reword(text, {**INLINE, **FILES}[name], name)
    if agent != "codex":
        text = reword(text, {"dsh": DSH, "antigravity": AGY}[agent][name], name, agent)
    return text.replace("~/.codex", home)
