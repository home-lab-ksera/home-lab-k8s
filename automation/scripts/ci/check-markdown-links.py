#!/usr/bin/env python3
"""リポジトリ内の Markdown の相対リンクと見出しアンカーが存在するか確認する。

外部 URL（http/https など）は対象外。コードブロックとインラインコードの中も見ない。
GitHub の表示と同じように、見出しのアンカーは小文字にして記号を落とし、空白をハイフンにする。
"""

from pathlib import Path
import re
import sys
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[3]
SKIP_DIRS = {".git", ".venv", "node_modules", "target", "charts", "vendor-charts"}
EXTERNAL_PREFIXES = ("http://", "https://", "mailto:", "tel:", "ftp://", "data:")
INLINE_CODE = re.compile(r"(`+)(.+?)\1")
INLINE_LINK = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
REFERENCE_LINK = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*(\S+)")
FENCE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")
HEADING = re.compile(r"^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$")


def markdown_files(root):
    for path in sorted(root.rglob("*.md")):
        if any(part in SKIP_DIRS for part in path.relative_to(root).parts):
            continue
        yield path


def strip_inline(text):
    """リンクの表示文字からコードと強調の記号を落とす。"""
    text = INLINE_CODE.sub(r"\2", text)
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]+>", "", text)
    return text.replace("`", "").replace("*", "")


def slug(text):
    text = strip_inline(text).strip().lower()
    kept = []
    for ch in text:
        if ch.isalnum() or ch in "-_ ":
            kept.append(ch)
    return "".join(kept).replace(" ", "-")


def anchors(path):
    seen = {}
    result = set()
    in_fence = None
    for line in path.read_text(encoding="utf-8").splitlines():
        fence = FENCE.match(line)
        if fence:
            marker = fence.group(1)[0]
            if in_fence is None:
                in_fence = marker
            elif in_fence == marker:
                in_fence = None
            continue
        if in_fence:
            continue
        match = HEADING.match(line)
        if not match:
            continue
        base = slug(match.group(2))
        count = seen.get(base, 0)
        seen[base] = count + 1
        result.add(base if count == 0 else f"{base}-{count}")
    return result


def links_in(path):
    in_fence = None
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        fence = FENCE.match(line)
        if fence:
            marker = fence.group(1)[0]
            if in_fence is None:
                in_fence = marker
            elif in_fence == marker:
                in_fence = None
            continue
        if in_fence:
            continue
        cleaned = INLINE_CODE.sub("", line)
        for match in INLINE_LINK.finditer(cleaned):
            yield number, match.group(1).strip("<>")
        ref = REFERENCE_LINK.match(cleaned)
        if ref:
            yield number, ref.group(1).strip("<>")


def check(root=ROOT):
    root = root.resolve()
    issues = []
    anchor_cache = {}
    for path in markdown_files(root):
        for number, target in links_in(path):
            if not target or target.startswith("#"):
                relative, fragment = "", target[1:]
            elif target.lower().startswith(EXTERNAL_PREFIXES):
                continue
            else:
                relative, _, fragment = target.partition("#")
                relative = unquote(relative)
                fragment = unquote(fragment)
            destination = path if not relative else (path.parent / relative).resolve()
            if not destination.exists():
                issues.append(f"{path.relative_to(root)}:{number}: link target does not exist: {target}")
                continue
            if fragment and destination.is_file() and destination.suffix == ".md":
                if destination not in anchor_cache:
                    anchor_cache[destination] = anchors(destination)
                if fragment not in anchor_cache[destination]:
                    issues.append(f"{path.relative_to(root)}:{number}: heading anchor does not exist: {target}")
    return issues


def main():
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT
    issues = check(root)
    for issue in issues:
        print(f"[NG] {issue}", file=sys.stderr)
    if not issues:
        print("[OK] Markdown links and anchors")
    return bool(issues)


if __name__ == "__main__":
    sys.exit(main())
