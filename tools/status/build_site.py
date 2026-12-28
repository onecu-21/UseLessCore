#!/usr/bin/env python3
"""Build docs/status.md and the public status page from docs/status.json.

Only the generated page goes into build/site, so the web server never exposes
the repository itself.
"""
import html
import json
import os
import re
import subprocess
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STATES = {"todo": "예정", "doing": "진행 중", "review": "검토 중", "done": "완료"}
CORES = (("e_core", "E-core"), ("p_core", "P-core"))


def inline(text):
    text = html.escape(text)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    return re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)


def cells(line):
    return [c.strip() for c in line.strip().strip("|").split("|")]


def table(head, rows):
    out = ['<div class="scroll"><table><thead><tr>']
    out += [f"<th>{h}</th>" for h in head]
    out.append("</tr></thead><tbody>")
    for row in rows:
        out.append("<tr>" + "".join(f"<td>{c}</td>" for c in row) + "</tr>")
    out.append("</tbody></table></div>")
    return "".join(out)


def markdown(text):
    """Convert the subset of Markdown used in docs/spec_plan.md."""
    out, lines, i = [], text.splitlines(), 0
    while i < len(lines):
        line = lines[i]
        if not line.strip():
            i += 1
        elif m := re.match(r"(#+) (.*)", line):
            level = min(len(m[1]) + 1, 5)
            out.append(f"<h{level}>{inline(m[2])}</h{level}>")
            i += 1
        elif line.startswith("|"):
            block = []
            while i < len(lines) and lines[i].startswith("|"):
                block.append([inline(c) for c in cells(lines[i])])
                i += 1
            out.append(table(block[0], block[2:]))
        elif m := re.match(r"(-|\d+\.) ", line):
            tag = "ul" if m[1] == "-" else "ol"
            items = []
            while i < len(lines) and (n := re.match(r"(?:-|\d+\.) (.*)", lines[i])):
                items.append(f"<li>{inline(n[1])}</li>")
                i += 1
            out.append(f"<{tag}>{''.join(items)}</{tag}>")
        else:
            para = []
            while i < len(lines) and lines[i].strip() and not re.match(r"#|\||- |\d+\. ", lines[i]):
                para.append(lines[i])
                i += 1
            if not para:  # a line no rule matched; never loop forever
                para.append(lines[i])
                i += 1
            out.append(f"<p>{inline(' '.join(para))}</p>")
    return "\n".join(out)


def result(suite, core):
    passed = suite[core]
    return "미실행" if passed is None else f"{passed} / {suite['total']}"


def main():
    data = json.loads((ROOT / "docs/status.json").read_text(encoding="utf-8"))
    suites, miles = data["suites"], data["milestones"]
    total = sum(s["total"] for s in suites)
    assert all(m["state"] in STATES for m in miles), "unknown milestone state"
    for s in suites:
        for key, _ in CORES:
            assert s[key] is None or 0 <= s[key] <= s["total"], f"bad count in {s['name']}"

    suite_rows = [[s["name"], str(s["total"])] + [result(s, k) for k, _ in CORES] for s in suites]
    mile_rows = [[m["id"], m["core"], m["what"], STATES[m["state"]]] for m in miles]
    suite_head = ["스위트", "테스트 수", "E-core 통과", "P-core 통과"]
    mile_head = ["단계", "코어", "내용", "상태"]

    def md(head, rows):
        body = [head, ["---"] * len(head)] + rows
        return "\n".join("| " + " | ".join(r) + " |" for r in body)

    (ROOT / "docs/status.md").write_text(
        "# 구현 현황\n\n<!-- docs/status.json에서 자동 생성. 직접 고치지 말 것 -->\n\n"
        f"{data['phase']}\n\n## 테스트\n\n{md(suite_head, suite_rows)}\n\n"
        f"## 마일스톤\n\n{md(mile_head, mile_rows)}\n",
        encoding="utf-8",
    )

    cards = []
    for key, name in CORES:
        ran = [s for s in suites if s[key] is not None]
        passed = sum(s[key] for s in ran)
        note = f"{len(ran)} / {len(suites)} 스위트 실행" if ran else "아직 실행한 테스트 없음"
        cards.append(
            f'<section class="card"><h2>{name}</h2><p class="num">{passed}<span> / {total}</span></p>'
            f'<progress max="{total}" value="{passed}" aria-label="{name} 통과한 테스트"></progress><p>{note}</p></section>'
        )
    git = subprocess.run(["git", "log", "-1", "--format=%h"], cwd=ROOT, capture_output=True, text=True)
    commit = git.stdout.strip() or "없음"
    esc = lambda rows: [[html.escape(c).replace("-core", "\u2011core") for c in r] for r in rows]
    plan = markdown((ROOT / "docs/spec_plan.md").read_text(encoding="utf-8"))
    page = f"""<!DOCTYPE html>
<html lang="ko"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex"><meta http-equiv="refresh" content="60">
<title>UseLessCore 현황</title><style>
:root{{color-scheme:light dark;--bg:#f6f7f5;--fg:#1c2321;--mute:#5a6662;--line:#cfd6d2;--card:#fff;--acc:#0b6e5b}}
@media(prefers-color-scheme:dark){{:root{{--bg:#131817;--fg:#e4eae7;--mute:#9aa8a3;--line:#33403c;--card:#1b2220;--acc:#4fc3a8}}}}
*{{box-sizing:border-box}}body{{margin:0;background:var(--bg);color:var(--fg);font:16px/1.65 system-ui,"Malgun Gothic",sans-serif;word-break:keep-all;overflow-wrap:anywhere}}
main{{max-width:60rem;margin:auto;padding:2.5rem 1.25rem 4rem}}h1{{font-size:1.9rem;line-height:1.25;margin:0 0 .25rem}}h2{{font-size:1.3rem;margin:2.25rem 0 .75rem}}h3{{font-size:1.1rem;margin:1.75rem 0 .5rem}}
.mute{{color:var(--mute)}}.cards{{display:grid;grid-template-columns:repeat(auto-fit,minmax(15rem,1fr));gap:1rem;margin-top:1.5rem}}
.card{{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:1.1rem 1.25rem}}.card h2{{margin:0;font-size:1rem}}.card p{{margin:.35rem 0 0;color:var(--mute)}}
.card .num{{font-size:2.4rem;line-height:1.2;color:var(--fg);font-variant-numeric:tabular-nums}}.num span{{font-size:1.1rem;color:var(--mute)}}
progress{{width:100%;height:.5rem;accent-color:var(--acc)}}.scroll{{overflow-x:auto}}table{{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}}
th,td{{text-align:left;padding:.5rem .75rem .5rem 0;border-bottom:1px solid var(--line);vertical-align:top}}th{{color:var(--mute);font-weight:600;white-space:nowrap}}td:first-child{{min-width:5rem}}
code{{font-family:ui-monospace,Consolas,monospace;font-size:.9em}}details{{margin-top:2.5rem;border-top:1px solid var(--line);padding-top:1rem}}summary{{cursor:pointer;font-size:1.3rem;font-weight:700}}summary:focus-visible{{outline:2px solid var(--acc);outline-offset:4px}}
</style></head><body><main>
<h1>UseLessCore 현황</h1><p class="mute">{html.escape(data["phase"])}</p>
<div class="cards">{"".join(cards)}</div>
<h2>마일스톤</h2>{table(mile_head, esc(mile_rows))}
<h2>스위트별 테스트</h2>{table(suite_head, esc(suite_rows))}
<details open><summary>설계 계획</summary>{plan}</details>
<p class="mute">커밋 {html.escape(commit)}, {datetime.now():%Y-%m-%d %H:%M} 생성</p>
</main></body></html>
"""
    site = ROOT / "build/site"
    site.mkdir(parents=True, exist_ok=True)
    tmp = site / ".index.tmp"
    tmp.write_text(page, encoding="utf-8")
    os.replace(tmp, site / "index.html")
    print(f"wrote {site / 'index.html'} (commit {commit}, {total} tests)")


if __name__ == "__main__":
    main()
