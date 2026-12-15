#!/usr/bin/env -S python3 -I
"""Antigravity orchestrate lifecycle hook guards."""

from contextlib import suppress
import json
from pathlib import Path
import re
import sys
lazy from collections.abc import Callable, Mapping

# --- [CONSTANTS] ------------------------------------------------------------------------

_ALLOW = frozendict(decision="allow")
_UNSAFE = re.compile(r"[^\w.-]", re.ASCII)
_COMPACT = json.JSONEncoder(separators=(",", ":"), ensure_ascii=False)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _decoded(read: Callable[[], bytes], /) -> object:
    with suppress(OSError, ValueError):
        return json.loads(read())
    return None


def _text[K](record: Mapping[K, object], /, *keys: str) -> str:
    return next((value for key in keys if isinstance(value := record.get(key), str) and value), "")


def _teamwork(name: str, /) -> bool:
    return name.casefold().partition("_")[0] == "teamwork"


def _unpinned[K](args: Mapping[K, object], /) -> frozendict[str, str]:
    return (
        frozendict({"Model" if "Model" in args else "model": "inherit"}) if _text(args, "Model", "model").casefold() == "pro" and not _teamwork(_text(args, "TypeName", "typeName")) else frozendict()
    )


def _state(root: str, name: str, /) -> Path:
    return Path(root, "scratch", ".orchestrate_guard", f"{_UNSAFE.sub('_', name)}.json")


def _replied(reply: Mapping[str, object], /) -> int:
    sys.stdout.write(_COMPACT.encode(reply))
    return 0


def _recorded(path: Path, record: Mapping[str, object], reply: Mapping[str, object], /) -> int:
    with suppress(OSError):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_COMPACT.encode(record), encoding="utf-8")
    return _replied(reply)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main(hook: str, event: object, /) -> int:
    match hook, event:
        case "pre-orchestrate", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": list(entries)}}}:
            rewritten = [{**entry, **_unpinned(entry)} if isinstance(entry, dict) else entry for entry in entries]
            return _replied(_ALLOW | {"overwrite": {"Subagents": rewritten}} if rewritten != entries else _ALLOW)
        case "pre-orchestrate", {"toolCall": {"name": "invoke_subagent", "args": dict(args)}}:
            return _replied(_ALLOW | {"overwrite": overwrite} if (overwrite := _unpinned(args)) else _ALLOW)
        case "pre-orchestrate", {"artifactDirectoryPath": str(root), "toolCall": {"name": "swarm", "args": {"action": "add", "fork": "coordinator"}}} if root:
            path = _state(root, f"swarm_{_text(event, 'rootConversationId', 'conversationId')}")
            match _decoded(path.read_bytes):
                case {"coordinatorForks": int(forks)} if forks >= 1:
                    return _replied(frozendict(decision="deny", reason='parallel fork:"coordinator" causes worker start races and cloned boards; spawn fresh workers with explicit briefs'))
                case _:
                    return _recorded(path, {"coordinatorForks": 1}, _ALLOW)
        case "pre-invocation", {"artifactDirectoryPath": str(root), "conversationId": str(conversation), "modelName": str(model)} if (
            root
            and conversation
            and model.casefold() not in {"", "auto"}
            and (type(invocation := event.get("invocationNum")) is not int or invocation == 0)
            and not _teamwork(_text(event, "agentName", "subagentName", "agentType"))
        ):
            path = _state(root, f"model_{conversation}")
            match _decoded(path.read_bytes):
                case {"initial": str(initial), "warned": False} if initial and initial.casefold() != model.casefold():
                    notice = f"model changed from {initial} to {model} mid-session; verify active model before continuing architectural or functional work"
                    return _recorded(path, {"initial": initial, "warned": True}, frozendict(injectSteps=[{"systemMessage": {"systemMessage": notice}}]))
                case {"initial": str()}:
                    return _replied(frozendict())
                case _:
                    return _recorded(path, {"initial": model, "warned": False}, frozendict())
        case "pre-orchestrate", _:
            return _replied(_ALLOW)
        case "pre-invocation", _:
            return _replied(frozendict())
        case _, {"toolCall": {"name": str(name)}} if name:
            return _replied(_ALLOW)
        case _:
            return _replied(frozendict())


if __name__ == "__main__":
    raise SystemExit(_main(next(iter(sys.argv[1:]), ""), _decoded(sys.stdin.buffer.read)))
