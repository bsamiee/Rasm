#!/usr/bin/env -S python3 -I
"""Antigravity orchestrate lifecycle hook guards."""

from contextlib import suppress
import json
from pathlib import Path
import re
import sys
lazy from collections.abc import Callable, Iterable, Mapping

# --- [CONSTANTS] ------------------------------------------------------------------------

_ALLOW = frozendict(decision="allow")
_UNSAFE = re.compile(r"[^\w.-]", re.ASCII)
_COMPACT = json.JSONEncoder(separators=(",", ":"), ensure_ascii=False)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _decoded(read: Callable[[], bytes], /) -> object:
    with suppress(OSError, ValueError):
        return json.loads(read(), object_pairs_hook=frozendict, array_hook=tuple)
    return None


def _text(read: Callable[[str], object], /, *keys: str) -> str:
    return next((value for key in keys if isinstance(value := read(key), str) and value), "")


def _teamwork(name: str, /) -> bool:
    return name.casefold().partition("_")[0] == "teamwork"


def _unpinned(fields: Iterable[tuple[object, object]], /) -> frozendict[str, str]:
    read = dict(fields).get
    model = _text(read, "Model", "model")
    return frozendict({"Model" if read("Model") == model else "model": "inherit"}) if model.casefold() == "pro" and not _teamwork(_text(read, "TypeName", "typeName")) else frozendict()


def _state(root: str, name: str, /) -> Path:
    return Path(root, "scratch", ".orchestrate_guard", f"{_UNSAFE.sub('_', name)}.json")


def _recorded(path: Path, record: Mapping[str, object], /) -> None:
    with suppress(OSError):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_COMPACT.encode(record), encoding="utf-8")


# --- [COMPOSITION] ----------------------------------------------------------------------


def _reply(hook: str, event: object, /) -> Mapping[str, object]:
    match hook, event:
        case "pre-orchestrate", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": tuple(entries)}}}:
            rewritten = tuple(entry | _unpinned(entry.items()) if isinstance(entry, frozendict) else entry for entry in entries)
            return _ALLOW | {"overwrite": {"Subagents": rewritten}} if rewritten != entries else _ALLOW
        case "pre-orchestrate", {"toolCall": {"name": "invoke_subagent", "args": frozendict() as args}}:
            return _ALLOW | {"overwrite": overwrite} if (overwrite := _unpinned(args.items())) else _ALLOW
        case "pre-orchestrate", {"artifactDirectoryPath": str(root), "toolCall": {"name": "swarm", "args": {"action": "add", "fork": "coordinator"}}} if root:
            path = _state(root, f"swarm_{_text(event.get, 'rootConversationId', 'conversationId')}")
            match _decoded(path.read_bytes):
                case {"coordinatorForks": int(forks)} if forks >= 1:
                    return frozendict(decision="deny", reason='parallel fork:"coordinator" causes worker start races and cloned boards; spawn fresh workers with explicit briefs')
                case _:
                    _recorded(path, {"coordinatorForks": 1})
                    return _ALLOW
        case "pre-invocation", {"artifactDirectoryPath": str(root), "conversationId": str(conversation), "modelName": str(model)} if (
            root
            and conversation
            and model.casefold() not in {"", "auto"}
            and (type(invocation := event.get("invocationNum")) is not int or invocation == 0)
            and not _teamwork(_text(event.get, "agentName", "subagentName", "agentType"))
        ):
            path = _state(root, f"model_{conversation}")
            match _decoded(path.read_bytes):
                case {"initial": str(initial), "warned": False} if initial and initial.casefold() != model.casefold():
                    notice = f"model changed from {initial} to {model} mid-session; verify active model before continuing architectural or functional work"
                    _recorded(path, {"initial": initial, "warned": True})
                    return frozendict(injectSteps=[{"systemMessage": {"systemMessage": notice}}])
                case {"initial": str()}:
                    return frozendict()
                case _:
                    _recorded(path, {"initial": model, "warned": False})
                    return frozendict()
        case "pre-orchestrate", _:
            return _ALLOW
        case "pre-invocation", _:
            return frozendict()
        case _, {"toolCall": {"name": str(name)}} if name:
            return _ALLOW
        case _:
            return frozendict()


if __name__ == "__main__":
    sys.stdout.write(_COMPACT.encode(_reply(next(iter(sys.argv[1:]), ""), _decoded(sys.stdin.buffer.read))))
