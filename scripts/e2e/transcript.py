#!/usr/bin/env python3
"""Read a Claude Code transcript (.jsonl) for scripts/e2e.sh.

  transcript.py replies FILE MARKER     assistant text blocks written after the last user prompt containing
                                        MARKER (JSON list of strings)
  transcript.py results FILE NEEDLE     everything that is NOT an assistant message or a typed prompt (tool
                                        results, task notifications, attachments) and contains NEEDLE
                                        (JSON list of {"type", "text"})
  transcript.py count FILE              number of entries (sanity check that a transcript is non-trivial)
"""
import json
import sys


def entries(path):
    with open(path, errors="replace") as f:
        for line in f:
            try:
                yield json.loads(line)
            except ValueError:
                continue


def flat(content):
    """All text in a message content (str or list of blocks), tool results included."""
    if isinstance(content, str):
        return content
    out = []
    for b in content or []:
        if isinstance(b, str):
            out.append(b)
        elif isinstance(b, dict):
            if b.get("type") == "text":
                out.append(b.get("text", ""))
            elif b.get("type") == "tool_result":
                out.append(flat(b.get("content")))
            else:
                out.append(json.dumps(b, ensure_ascii=False))
    return "\n".join(out)


def is_typed_prompt(e):
    if e.get("type") != "user":
        return False
    c = (e.get("message") or {}).get("content")
    if isinstance(c, str):
        return True
    return isinstance(c, list) and all(isinstance(b, dict) and b.get("type") == "text" for b in c)


def main():
    cmd, path = sys.argv[1], sys.argv[2]
    es = list(entries(path))
    if cmd == "count":
        print(len(es))
    elif cmd == "replies":
        marker = sys.argv[3]
        last = -1
        for i, e in enumerate(es):
            if is_typed_prompt(e) and marker in flat((e.get("message") or {}).get("content")):
                last = i
        out = []
        if last >= 0:
            for e in es[last + 1:]:
                if e.get("type") == "assistant":
                    for b in (e.get("message") or {}).get("content") or []:
                        if isinstance(b, dict) and b.get("type") == "text":
                            out.append(b["text"])
        print(json.dumps(out))
    elif cmd == "results":
        needle = sys.argv[3]
        out = []
        for e in es:
            if e.get("type") in ("assistant",) or is_typed_prompt(e):
                continue
            text = flat((e.get("message") or {}).get("content")) if e.get("message") else ""
            blob = text + "\n" + json.dumps(e.get("toolUseResult", ""), ensure_ascii=False) + "\n" + \
                json.dumps(e.get("attachment", ""), ensure_ascii=False)
            if needle in blob:
                out.append({"type": e.get("type"), "text": blob.strip()[:2000]})
        print(json.dumps(out))
    else:
        sys.exit("unknown command")


if __name__ == "__main__":
    main()
