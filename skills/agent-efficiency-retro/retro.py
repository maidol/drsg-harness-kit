#!/usr/bin/env python3
"""会话效率复盘：从 Claude Code、Codex、dsh 或 Antigravity 的会话记录里统计「为什么慢」。

用法:
  retro.py --project <目录名的 glob> [--since ISO|epoch] [--until ISO|epoch]
  retro.py --agent codex|dsh|antigravity --project <项目绝对路径> [--since …] [--until …]

  --project 匹配 ~/.claude/projects/ 下的目录名，例如 '-data-projects-sub2api*'
            （项目路径里的 / 和 . 都换成 -；worktree 会带 --claude-worktrees-<名>）。
  主会话 = 目录下的 *.jsonl；子代理 = */subagents/*.jsonl。
  Codex 的记录按日期存放，按记录开头的工作目录挑选，子目录里开的会话也算；
  先由 codex_transcript.py 换算成同样的行。dsh 也这样挑选，由 dsh_transcript.py 换算；
  Antigravity（agy）按它自己的会话目录表挑选，由 agy_transcript.py 换算。

只读 transcript，不写任何东西。口径见同目录 SKILL.md。
"""
import argparse
import collections
import glob
import importlib
import json
import os
import re
import statistics
import sys
from datetime import datetime, timezone

# 验收判定的写法见 claude/CROSS-PROJECT-REVIEW.md「原因类别」。
PASS_RE = re.compile(r'^验收通过(?:并授权提交)?：')
FAIL_RE = re.compile(r'^验收不通过(（转主模型出计划）)?：\s*(?:\[([^\]]*)\])?')
REVIEW_RE = re.compile(r'^设计(通过|有条件通过|需修订|待决策)(?:，计划(?:通过|有条件通过|需修订|待决策))?：')
ESCAPE_RE = re.compile(r'^验收逃逸：')
ORIGIN_EVENT_RE = re.compile(r'evt-[A-Za-z0-9._-]+-(\d{10})-[0-9a-f]{6}')
ORIGIN_SHA_RE = re.compile(r'\b(?=[0-9]*[a-f])[0-9a-f]{7,40}\b')
LAYER = {'判据缺失': '判据', '理解偏差': '判据', '方案不成立': '设计',
         '漏测边界': '计划/验收测试', '范围偏移': '计划/验收测试',
         '钻判据空子': '判据+验收测试', '约定不符': '计划'}

BINS = [(0, 50e3), (50e3, 100e3), (100e3, 200e3), (200e3, 300e3),
        (300e3, 400e3), (400e3, 500e3), (500e3, float('inf'))]


def ts(s):
    return datetime.fromisoformat(s.replace('Z', '+00:00')).timestamp()


def parse_time(s):
    if s is None:
        return None
    return float(s) if re.fullmatch(r'\d+(\.\d+)?', s) else ts(s)


def reader_of(agent):
    """<agent>_transcript.py：在仓库里就在旁边的 tools/，安装后在 ~/.drsg-memory/tools。"""
    name = agent + '_transcript'
    memory = os.environ.get('DRSG_MEM_DIR') or os.path.expanduser('~/.drsg-memory')
    for tools in (os.path.join(os.path.dirname(os.path.realpath(__file__)), '..', '..', 'tools'), os.path.join(memory, 'tools')):
        if os.path.exists(os.path.join(tools, name + '.py')):
            sys.path.insert(0, tools)
            return importlib.import_module(name)
    raise SystemExit(f'找不到 {name}.py：先运行 kit 的 setup.sh')


def dsh_files(reader, project):
    """（主会话文件，子代理文件）。"""
    project = os.path.realpath(os.path.expanduser(project))
    mains, subs = [], []
    for path in reader.files():
        about = reader.about(path)
        if (os.path.realpath(about.get('cwd') or '/') + '/').startswith(project + '/'):
            (subs if about.get('origin') == 'subagent' else mains).append(path)
    return mains, subs


def agy_files(reader, project):
    """（主会话文件，子代理文件）。"""
    project = os.path.realpath(os.path.expanduser(project))
    mains, subs = [], []
    for path, directory, below in reader.sessions():
        if (os.path.realpath(directory) + '/').startswith(project + '/'):
            (subs if below else mains).append(path)
    return mains, subs


def codex_files(reader, project):
    """（主会话文件，子代理文件）。Codex 自己的审批会话（guardian）不算。"""
    home = os.environ.get('CODEX_HOME') or os.path.expanduser('~/.codex')
    project = os.path.realpath(os.path.expanduser(project))
    mains, subs = [], []
    for path in sorted(glob.glob(home + '/sessions/*/*/*/*.jsonl') + glob.glob(home + '/archived_sessions/*.jsonl')):
        about = reader.about(path)
        if not (os.path.realpath(about.get('cwd') or '/') + '/').startswith(project + '/'):
            continue
        source = about.get('source')
        if not isinstance(source, dict):
            mains.append(path)
        elif source.get('subagent') != {'other': 'guardian'}:
            subs.append(path)
    return mains, subs


def claude_rows(path):
    for line in open(path, errors='ignore'):
        try:
            yield json.loads(line)
        except ValueError:
            continue


def load(path, since, until, read=claude_rows):
    rows = []
    for o in read(path):
        t = o.get('timestamp')
        if not t:
            continue
        t = ts(t)
        if (since and t < since) or (until and t > until):
            continue
        o['_t'] = t
        rows.append(o)
    return rows


def analyse(rows):
    """一个 transcript 文件 → 调用、轮次、耗时点、报错。"""
    calls = []            # (name, input)
    per_msg = collections.Counter()
    pending = {}
    lat = []              # (prompt_tokens, cache_hit_ratio, seconds, output_tokens)
    waits = []            # 等人的秒数
    nsf = []              # no such file 报错的命令
    posts = []            # (时间, tool_use id, 工具名, 输入)：审核方发出的判定候选
    errored = set()       # 返回 is_error 的 tool_use id
    replies = {}          # event_reply 的 tool_use id -> (时间, 工具名, 输入)，等结果里读出收件项目
    seen_msg = set()
    prev_user_t = None
    last_t = None
    for o in rows:
        t, m = o['_t'], o.get('message') or {}
        if o.get('type') == 'assistant':
            mid = m.get('id')
            for c in m.get('content') or []:
                if isinstance(c, dict) and c.get('type') == 'tool_use' and c['id'] not in pending:
                    pending[c['id']] = (c['name'], c.get('input', {}))
                    calls.append((c['name'], c.get('input', {})))
                    if c['name'].endswith(('__event_post', '__commit_auth_post')):
                        posts.append((t, c['id'], c['name'], c.get('input', {})))
                    elif c['name'].endswith('__event_reply'):
                        replies[c['id']] = (t, c['name'], c.get('input', {}))
                    per_msg[mid] += 1
            if mid not in seen_msg:
                seen_msg.add(mid)
                if prev_user_t is not None:
                    u = m.get('usage') or {}
                    inp = u.get('input_tokens', 0) or 0
                    cr = u.get('cache_read_input_tokens', 0) or 0
                    out = u.get('output_tokens', 0) or 0
                    dt = t - prev_user_t
                    if 0 < dt < 600 and inp + cr > 0:
                        lat.append((inp + cr, cr / (inp + cr), dt, out))
                    prev_user_t = None
        elif o.get('type') == 'user':
            content = m.get('content')
            if isinstance(content, str) and last_t is not None and t - last_t > 120:
                waits.append(t - last_t)
            if isinstance(content, list):
                for c in content:
                    if isinstance(c, dict) and c.get('type') == 'tool_result':
                        if c.get('is_error'):
                            errored.add(c.get('tool_use_id'))
                        out = c.get('content')
                        out = out if isinstance(out, str) else json.dumps(out, ensure_ascii=False)
                        reply = replies.pop(c.get('tool_use_id'), None)
                        posted = re.search(r'posted evt-\S+? to (/[^\s"\\]+)', out)
                        if reply and posted:
                            rt, rname, rinp = reply
                            posts.append((rt, c.get('tool_use_id'), rname,
                                          dict(rinp, recipient=posted.group(1))))
                        if 'no such file or directory' in out.lower():
                            name, inp = pending.get(c.get('tool_use_id'), ('?', {}))
                            nsf.append((inp.get('command') or inp.get('file_path') or name)[:80])
            prev_user_t = t
        last_t = t
    return calls, per_msg, lat, waits, nsf, [p for p in posts if p[1] not in errored]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--agent', choices=('claude', 'codex', 'dsh', 'antigravity'), default='claude')
    ap.add_argument('--project', required=True)
    ap.add_argument('--since')
    ap.add_argument('--until')
    a = ap.parse_args()
    since, until = parse_time(a.since), parse_time(a.until)
    base = os.path.expanduser('~/.claude/projects/')
    read = claude_rows
    if a.agent == 'codex':
        reader = reader_of('codex')
        base, read = 'Codex 会话，项目 ', lambda path: reader.rows(path, sys.maxsize)
        mains, subs = codex_files(reader, a.project)
    elif a.agent == 'dsh':
        reader = reader_of('dsh')
        base, read = 'dsh 会话，项目 ', reader.read
        mains, subs = dsh_files(reader, a.project)
    elif a.agent == 'antigravity':
        reader = reader_of('agy')
        base, read = 'Antigravity 会话，项目 ', lambda path: reader.rows(path, sys.maxsize)
        mains, subs = agy_files(reader, a.project)
    else:
        mains = glob.glob(base + a.project + '/*.jsonl')
        subs = glob.glob(base + a.project + '/*/subagents/*.jsonl')
    if not mains and not subs:
        raise SystemExit(f'没有匹配的 transcript：{base}{a.project}')

    agg = {'main': [], 'sub': []}
    per_msg = collections.Counter()
    lat, waits, nsf, posts = [], [], [], []
    span = []
    for kind, files in (('main', mains), ('sub', subs)):
        for f in files:
            rows = load(f, since, until, read)
            if not rows:
                continue
            span += [rows[0]['_t'], rows[-1]['_t']]
            c, pm, la, w, n, po = analyse(rows)
            posts += po
            agg[kind] += c
            per_msg.update({(f, k): v for k, v in pm.items()})
            lat += la
            if kind == 'main':
                waits += w
            nsf += n

    allc = agg['main'] + agg['sub']
    fmt = lambda t: datetime.fromtimestamp(t, timezone.utc).strftime('%m-%d %H:%M')
    print(f'# 范围 {fmt(min(span))} → {fmt(max(span))} UTC，主会话文件 {len(mains)}，子代理文件 {len(subs)}')

    print('\n## 1. 工具调用（按 tool_use id 去重）')
    print(f'主会话 {len(agg["main"])} 次，子代理 {len(agg["sub"])} 次，合计 {len(allc)}')
    tools = collections.Counter(n for n, _ in allc)
    print('分布:', ', '.join(f'{k} {v}' for k, v in tools.most_common(12)))

    print('\n## 2. 一轮多调用比例')
    dist = collections.Counter(per_msg.values())
    multi = sum(v for k, v in dist.items() if k > 1)
    total = sum(dist.values())
    print(f'带工具的回复 {total} 次，其中一次发起多个调用的 {multi} 次（{multi / max(total, 1):.0%}）')

    print('\n## 3. 单轮耗时 vs 上下文（缓存命中 >90%、输出 <200 token 的轮）')
    print(f'{"上下文":>12} {"轮数":>6} {"中位":>7} {"p90":>7}')
    for lo, hi in BINS:
        s = sorted(p[2] for p in lat if lo <= p[0] < hi and p[1] > 0.9 and p[3] < 200)
        if len(s) >= 5:
            label = f'{int(lo / 1e3)}k-' + ('∞' if hi == float('inf') else f'{int(hi / 1e3)}k')
            print(f'{label:>12} {len(s):6d} {statistics.median(s):6.1f}s {s[int(len(s) * .9)]:6.1f}s')
    if lat:
        sizes = [p[0] for p in lat]
        print(f'全部轮次 n={len(lat)}，prompt 中位 {statistics.median(sizes) / 1e3:.0f}k，最大 {max(sizes) / 1e3:.0f}k；'
              f'模型轮次累计 {sum(p[2] for p in lat) / 60:.0f} 分')

    print('\n## 4. 重复劳动')
    reads = collections.Counter()
    gitc = collections.Counter()
    for n, i in allc:
        if n == 'Read':
            reads[os.path.basename(i.get('file_path', ''))] += 1
        if n == 'Bash':
            for path in i.get('reads') or ():      # Codex 用命令读文件
                reads[os.path.basename(path)] += 1
            cmd = i.get('command', '')
            m = re.search(r'git (?:-C \S+ )?(status|diff|log|show)', cmd)
            if m:
                gitc[m.group(1)] += 1
    print('被 Read 最多的文件:', ', '.join(f'{f}×{k}' for f, k in reads.most_common(6)))
    print('git 只读检查:', dict(gitc))
    orch = sum(tools[k] for k in ('ListAgents', 'SendMessage', 'Agent', 'SubagentHandback'))
    # drsg-events 也以 mcp__drsg 开头，但它是待办通道不是代码图，单列。
    graph = sum(v for k, v in tools.items()
                if ('graph' in k or k.startswith('mcp__drsg')) and 'event' not in k)
    events = sum(v for k, v in tools.items() if k.startswith('mcp__drsg-events__'))
    print(f'子代理调度调用 {orch} 次；代码图调用 {graph} 次；Event 调用 {events} 次')

    print('\n## 5. 等人（主会话 >2 分钟空档且下一条是用户文字）')
    print(f'{len(waits)} 次，合计 {sum(waits) / 60:.0f} 分')

    print('\n## 6. no such file or directory')
    print(f'{len(nsf)} 次；前几条:')
    for c in nsf[:6]:
        print('  ', c.replace('\n', ' '))

    verdicts(posts, since)


def escape_origin(ref, since):
    match = ORIGIN_EVENT_RE.search(ref or '')
    if match:
        key = match.group()
        return key, key, since is not None and int(match.group(1)) < since
    match = ORIGIN_SHA_RE.search(ref or '')
    if match:
        sha = match.group()
        return sha, sha + '（时间未知）', False
    return None, '未写原单', False


def verdicts(posts, since):
    """第 7 节：验收判定与标注的验收逃逸。按收件项目分单：同一项目同时只做一单，
    一次「通过」结束一单，之前的「不通过」都算这一单的轮次。"""
    print('\n## 7. 验收判定（本范围内发出的 event_post / event_reply / commit_auth_post）')
    seq = collections.defaultdict(list)       # 收件项目 -> [是否通过]
    reasons, layers = collections.Counter(), collections.Counter()
    npass = nfail = nesc = nreview = ndesign = 0
    escapes, origin_ids, unknown_count = [], set(), 0
    outside_window = False
    for _t, _id, name, inp in sorted(posts, key=lambda p: p[0]):
        who = inp.get('recipient', '?')
        summary = (inp.get('summary') or '').strip()
        if name.endswith('__event_post') and ESCAPE_RE.match(summary):
            origin_id, origin_label, outside = escape_origin(inp.get('ref'), since)
            escapes.append((_t, who, summary[:60], origin_label))
            if origin_id is None:
                unknown_count += 1
            else:
                origin_ids.add(origin_id)
            outside_window |= outside
            continue
        if name.endswith('__commit_auth_post') or PASS_RE.match(summary):
            npass += 1
            seq[who].append(True)
            continue
        m = FAIL_RE.match(summary)
        if m:
            nfail += 1
            nesc += bool(m.group(1))
            seq[who].append(False)
            tags = [x.strip() for x in re.split('[、,，]', m.group(2) or '') if x.strip()]
            for tag in tags or ['未标类别']:
                reasons[tag] += 1
                if tag in LAYER:
                    layers[LAYER[tag]] += 1
            continue
        m = REVIEW_RE.match(summary)
        if m:
            nreview += 1
            ndesign += m.group(1) == '需修订'
    print(f'验收判定 {npass + nfail} 次：通过 {npass}，不通过 {nfail}（其中升级 {nesc}）')
    rounds, open_tasks = [], 0
    for marks in seq.values():
        n = 0
        for ok in marks:
            n += 1
            if ok:
                rounds.append(n)
                n = 0
        open_tasks += n > 0
    first = sum(r == 1 for r in rounds)
    avg = sum(rounds) / len(rounds) if rounds else 0
    print(f'结单 {len(rounds)} 单，首次验收通过 {first} 单（{first / max(len(rounds), 1):.0%}），'
          f'平均 {avg:.1f} 轮；未结 {open_tasks} 单')
    print('原因类别:', ', '.join(f'{k} {v}' for k, v in reasons.most_common()) or '无')
    print('按层:', ', '.join(f'{k} {v}' for k, v in layers.most_common()) or '无')
    print(f'设计/计划评审 {nreview} 次，设计层退回 {ndesign} 次')
    if not escapes:
        print('验收逃逸：0（只认「验收逃逸：」前缀；窗口内没有标注）')
        return
    m = len(origin_ids) + unknown_count
    suffix = '（含窗口外原单）' if outside_window else ''
    if npass == 0:
        print(f'验收逃逸：{len(escapes)} 次，涉及 {m} 张原单；逃逸率 n/a{suffix}')
    else:
        print(f'验收逃逸：{len(escapes)} 次，涉及 {m} 张原单；逃逸率 '
              f'{m}/{npass} = {m / npass:.0%}{suffix}')
    for t, who, summary, origin in escapes:
        time = datetime.fromtimestamp(t, timezone.utc).strftime('%m-%d %H:%M')
        print(f'  {time} {who} {summary} {origin}')


if __name__ == '__main__':
    main()
