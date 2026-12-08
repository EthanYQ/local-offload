#!/usr/bin/env python3
"""Generate docs/assets/architecture.{zh,en}.svg from one layout.

Edit the labels in L or the layout below, then run from the repo root:
    python3 docs/assets/gen_architecture_svg.py docs/assets
"""
from html import escape
import sys

W, H = 1000, 600
SANS = "-apple-system, 'Segoe UI', 'PingFang SC', 'Microsoft YaHei', 'Noto Sans CJK SC', Helvetica, Arial, sans-serif"
MONO = "'SFMono-Regular', Consolas, 'Liberation Mono', Menlo, monospace"

L = {
  "zh": dict(
    title="local-offload 工作原理",
    win="工作端 · Windows 工作站", win_sub="独显 · 大内存 · 真实桌面会话",
    lin="推理端 · Linux（2C2G）", lin_sub="Claude Code 在这里思考、编辑代码",
    proj="项目目录", proj_win="D:\\…\\my-app", proj_lin="/root/dev/my-app",
    sshd="OpenSSH Server", sshd_sub="执行 run-task.ps1 任务",
    vite="Vite · tsc · build", vite_sub="由 run-task 在后台启动，脱离 SSH 会话",
    chrome="GPU Chrome", chrome_sub="计划任务在桌面会话启动 · 独立 profile",
    bridge="start-bridge.ps1", bridge_sub="主动连出：建立隧道并启动 Mutagen",
    winssh="ssh working-side", winssh_sub="reasoning/work-task.sh（命令自动 Base64）",
    noheavy="本机不跑 vite / tsc / build", noheavy_sub="2 GB 内存会 OOM，一律 offload",
    mcp="chrome-devtools MCP", mcp_sub="截图 · 控制台 · WebGL 验证",
    claude="Claude Code + SKILL.md", claude_sub="编辑 → 同步 → 在工作端验证",
    mutagen="Mutagen 双向同步", mutagen_sub="约 1–2 秒",
    tunnel="SSH 反向隧道", tunnel_sub1="只绑定推理端", tunnel_sub2="127.0.0.1",
    proj_win_sub="node_modules 只在这里安装", proj_lin_sub="Claude Code 在这里改代码",
    spawns="启动", loads="访问 :5173", opens="建立",
  ),
  "en": dict(
    title="How local-offload works",
    win="Working side · Windows workstation", win_sub="discrete GPU · plenty of RAM · real desktop",
    lin="Reasoning side · Linux (2C2G)", lin_sub="Claude Code thinks and edits code here",
    proj="Project folder", proj_win="D:\\…\\my-app", proj_lin="/root/dev/my-app",
    sshd="OpenSSH Server", sshd_sub="runs run-task.ps1 tasks",
    vite="Vite · tsc · build", vite_sub="started by run-task, detached from SSH",
    chrome="GPU Chrome", chrome_sub="desktop session via scheduled task · own profile",
    bridge="start-bridge.ps1", bridge_sub="outbound only: opens tunnel, starts Mutagen",
    winssh="ssh working-side", winssh_sub="reasoning/work-task.sh (commands sent as Base64)",
    noheavy="No vite / tsc / build here", noheavy_sub="2 GB RAM would OOM: always offload",
    mcp="chrome-devtools MCP", mcp_sub="screenshots · console · WebGL checks",
    claude="Claude Code + SKILL.md", claude_sub="edit → sync → verify on the working side",
    mutagen="Mutagen two-way sync", mutagen_sub="~1–2 s",
    tunnel="SSH reverse tunnel", tunnel_sub1="reasoning side's", tunnel_sub2="127.0.0.1 only",
    proj_win_sub="node_modules is installed only here", proj_lin_sub="Claude Code edits files here",
    spawns="spawns", loads="loads :5173", opens="opens",
  ),
}

C = dict(
  bg="#ffffff", ink="#0f172a", muted="#475569", line="#94a3b8",
  win_fill="#eff6ff", win_stroke="#bfdbfe", win_accent="#2563eb",
  lin_fill="#f0fdfa", lin_stroke="#99f6e4", lin_accent="#0f766e",
  tun_fill="#f5f3ff", tun_stroke="#a78bfa", tun_accent="#7c3aed",
  warn_fill="#fff7ed", warn_stroke="#fdba74", warn_accent="#c2410c",
  box="#ffffff", box_stroke="#e2e8f0",
)

ROWS = dict(A=104, B=200, C=296, D=392, E=488)
BH = 68
WX, LX, BW = 44, 596, 360   # box x for the working / reasoning side, box width

def t(x, y, s, size=13, weight=400, fill=None, family=SANS, anchor="start"):
    return (f'<text x="{x}" y="{y}" font-family="{family}" font-size="{size}" font-weight="{weight}" '
            f'fill="{fill or C["ink"]}" text-anchor="{anchor}">{escape(s)}</text>')

def box(x, y, title, sub, mono=None, accent=None, fill=None, stroke=None, pill=None):
    out = [f'<rect x="{x}" y="{y}" width="{BW}" height="{BH}" rx="10" fill="{fill or C["box"]}" '
           f'stroke="{stroke or C["box_stroke"]}" filter="url(#shadow)"/>',
           f'<rect x="{x}" y="{y + 12}" width="4" height="{BH - 24}" rx="2" fill="{accent}"/>',
           t(x + 18, y + 28, title, 15, 600)]
    if pill:
        pw = 34
        tx = x + 18 + 9.2 * len(title) + 8
        out.append(f'<rect x="{tx}" y="{y + 14}" width="{pw}" height="18" rx="9" fill="{accent}"/>')
        out.append(t(tx + pw / 2, y + 27, pill, 10.5, 700, "#ffffff", anchor="middle"))
    if mono:
        out.append(t(x + BW - 16, y + 28, mono, 13, 600, accent, MONO, "end"))
    out.append(t(x + 18, y + 50, sub, 12.5, 400, C["muted"]))
    return "\n".join(out)

def head(x, y, direction, color, size=9):
    """Filled triangle whose tip is at (x, y)."""
    h = size / 2 + 0.5
    pts = {
        "left":  [(x, y), (x + size, y - h), (x + size, y + h)],
        "right": [(x, y), (x - size, y - h), (x - size, y + h)],
        "up":    [(x, y), (x - h, y + size), (x + h, y + size)],
        "down":  [(x, y), (x - h, y - size), (x + h, y - size)],
    }[direction]
    return f'<polygon points="{" ".join(f"{a:g},{b:g}" for a, b in pts)}" fill="{color}"/>'

def hline(x1, x2, y, color, start=False, end=True, dash=None):
    """Horizontal arrow from x1 to x2 (head at x2; also at x1 when start)."""
    d = f' stroke-dasharray="{dash}"' if dash else ""
    sgn = 1 if x2 > x1 else -1
    a, b = x1 + (8 * sgn if start else 0), x2 - 8 * sgn
    out = [f'<line x1="{a}" y1="{y}" x2="{b}" y2="{y}" stroke="{color}" stroke-width="2"{d}/>']
    if end: out.append(head(x2, y, "right" if sgn > 0 else "left", color))
    if start: out.append(head(x1, y, "left" if sgn > 0 else "right", color))
    return "\n".join(out)

def vline(x, y1, y2, color, dash=None):
    d = f' stroke-dasharray="{dash}"' if dash else ""
    sgn = 1 if y2 > y1 else -1
    return (f'<line x1="{x}" y1="{y1}" x2="{x}" y2="{y2 - 7 * sgn}" stroke="{color}" stroke-width="1.6"{d}/>'
            + head(x, y2, "down" if sgn > 0 else "up", color, 8))

def render(lang):
    s = L[lang]
    r = ROWS
    mid = (WX + BW + LX) / 2  # 500
    parts = [
      f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" role="img" aria-labelledby="t">',
      f'<title id="t">{escape(s["title"])}</title>',
      '<defs>',
      '<filter id="shadow" x="-5%" y="-10%" width="110%" height="130%"><feDropShadow dx="0" dy="1" stdDeviation="1.5" flood-color="#0f172a" flood-opacity="0.08"/></filter>',
      '</defs>',
      f'<rect width="{W}" height="{H}" rx="18" fill="{C["bg"]}"/>',
      # panels
      f'<rect x="24" y="20" width="400" height="560" rx="16" fill="{C["win_fill"]}" stroke="{C["win_stroke"]}"/>',
      f'<rect x="576" y="20" width="400" height="560" rx="16" fill="{C["lin_fill"]}" stroke="{C["lin_stroke"]}"/>',
      t(WX, 52, s["win"], 18, 700, C["win_accent"]), t(WX, 74, s["win_sub"], 12.5, 400, C["muted"]),
      t(LX, 52, s["lin"], 18, 700, C["lin_accent"]), t(LX, 74, s["lin_sub"], 12.5, 400, C["muted"]),
      # tunnel pipe
      f'<rect x="436" y="{r["B"] - 24}" width="128" height="{r["E"] - r["B"] + 34}" rx="14" fill="{C["tun_fill"]}" stroke="{C["tun_stroke"]}" stroke-dasharray="6 4"/>',
      t(mid, r["B"] - 3, s["tunnel"], 12.5, 700, C["tun_accent"], anchor="middle"),
      t(mid, r["E"] - 16, s["tunnel_sub1"], 11, 400, C["tun_accent"], anchor="middle"),
      t(mid, r["E"] - 2, s["tunnel_sub2"], 11, 400, C["tun_accent"], anchor="middle"),
      # working-side boxes
      box(WX, r["A"], s["proj"], s["proj_win_sub"], s["proj_win"], C["win_accent"]),
      box(WX, r["B"], s["sshd"], s["sshd_sub"], ":22", C["win_accent"]),
      box(WX, r["C"], s["vite"], s["vite_sub"], ":5173", C["win_accent"]),
      box(WX, r["D"], s["chrome"], s["chrome_sub"], ":9222", C["win_accent"], pill="GPU"),
      box(WX, r["E"], s["bridge"], s["bridge_sub"], None, C["win_accent"]),
      # reasoning-side boxes
      box(LX, r["A"], s["proj"], s["proj_lin_sub"], s["proj_lin"], C["lin_accent"]),
      box(LX, r["B"], s["winssh"], s["winssh_sub"], "127.0.0.1:2222", C["lin_accent"]),
      box(LX, r["C"], s["noheavy"], s["noheavy_sub"], None, C["warn_accent"], C["warn_fill"], C["warn_stroke"]),
      box(LX, r["D"], s["mcp"], s["mcp_sub"], "127.0.0.1:9222", C["lin_accent"]),
      box(LX, r["E"], s["claude"], s["claude_sub"], None, C["lin_accent"]),
      # Mutagen (row A)
      hline(WX + BW + 4, LX - 4, r["A"] + BH / 2, C["muted"], start=True),
      t(mid, r["A"] + BH / 2 - 9, s["mutagen"], 12, 600, C["ink"], anchor="middle"),
      t(mid, r["A"] + BH / 2 + 18, s["mutagen_sub"], 11.5, 400, C["muted"], anchor="middle"),
      # tunnel forwards: requests flow reasoning side -> working side
      hline(LX - 4, WX + BW + 4, r["B"] + BH / 2, C["tun_accent"]),
      t(mid, r["B"] + BH / 2 - 9, "-R 2222 → 22", 12, 600, C["tun_accent"], MONO, "middle"),
      hline(LX - 4, WX + BW + 4, r["D"] + BH / 2, C["tun_accent"]),
      t(mid, r["D"] + BH / 2 - 9, "-R 9222 → 9222", 12, 600, C["tun_accent"], MONO, "middle"),
      # start-bridge opens the tunnel
      f'<path d="M {WX + BW + 4} {r["E"] + BH / 2} H {mid} V {r["E"] + 19}" fill="none" stroke="{C["tun_accent"]}" stroke-width="1.6" stroke-dasharray="5 4"/>',
      head(mid, r["E"] + 11, "up", C["tun_accent"], 8),
      t(mid + 8, r["E"] + BH / 2 - 2, s["opens"], 11.5, 600, C["tun_accent"]),
      # working-side inner arrows
      vline(WX + 110, r["B"] + BH, r["C"] - 3, C["line"]),
      t(WX + 118, r["B"] + BH + 18, s["spawns"], 11.5, 400, C["muted"]),
      vline(WX + 250, r["D"], r["C"] + BH + 3, C["line"]),
      t(WX + 258, r["D"] - 10, s["loads"], 11.5, 400, C["muted"]),
      '</svg>',
    ]
    return "\n".join(p for p in parts if p) + "\n"

out = sys.argv[1]
for lang in ("zh", "en"):
    with open(f"{out}/architecture.{lang}.svg", "w", encoding="utf-8") as f:
        f.write(render(lang))
