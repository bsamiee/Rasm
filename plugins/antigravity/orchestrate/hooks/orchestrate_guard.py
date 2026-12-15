#!/usr/bin/env -S python3 -I
"""Antigravity orchestrate lifecycle hook guards."""

from contextlib import suppress
import json
from pathlib import Path
import re
import sys
lazy from collections import deque
lazy from collections.abc import Mapping, Sequence
lazy from itertools import starmap

# --- [CONSTANTS] ------------------------------------------------------------------------

_ALLOW = frozendict(decision="allow")
_DENY = frozendict(decision="deny", reason='parallel fork:"coordinator" causes worker start races and cloned boards; spawn fresh workers with explicit briefs')
_UNSAFE = re.compile(r"[^\w.-]", re.ASCII)
_COMPACT = json.JSONEncoder(separators=(",", ":"), ensure_ascii=False)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EVENTS]


def _object(raw: str | bytes, /) -> Mapping[str, object]:
    with suppress(ValueError):
        match json.loads(raw):
            case dict(value):
                return value
            case _:
                return frozendict()
    return frozendict()


def _text[K](record: Mapping[K, object], /, *keys: str) -> str:
    return next((value for key in keys if isinstance(value := record.get(key), str) and value), "")


def _teamwork(name: str, /) -> bool:
    return name.casefold().partition("_")[0] == "teamwork"


def _unpinned[K](args: Mapping[K, object], /) -> frozendict[str, str]:
    return (
        frozendict({"Model" if "Model" in args else "model": "inherit"}) if _text(args, "Model", "model").casefold() == "pro" and not _teamwork(_text(args, "TypeName", "typeName")) else frozendict()
    )


# --- [STATE]


def _state(event: Mapping[str, object], name: str, /) -> tuple[Path, ...]:
    return tuple(Path(root, "scratch", ".orchestrate_guard", f"{_UNSAFE.sub('_', name)}.json") for root in (_text(event, "artifactDirectoryPath"),) if root)


def _read(paths: tuple[Path, ...], /) -> Mapping[str, object]:
    with suppress(OSError):
        return next((_object(path.read_bytes()) for path in paths), frozendict())
    return frozendict()


def _written(path: Path, payload: Mapping[str, object], /) -> None:
    with suppress(OSError):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_COMPACT.encode(payload), encoding="utf-8")


def _answered(reply: Mapping[str, object], writes: Mapping[Path, Mapping[str, object]] = frozendict(), /) -> int:
    deque(starmap(_written, writes.items()), maxlen=0)
    sys.stdout.write(_COMPACT.encode(reply))
    return 0


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main(argv: Sequence[str], /) -> int:
    match next(iter(argv[1:]), ""), (event := _object(sys.stdin.buffer.read())):
        case "pre-orchestrate", {"toolCall": {"name": "invoke_subagent", "args": {"Subagents": list(entries)}}}:
            rewritten = [{**entry, **_unpinned(entry)} if isinstance(entry, dict) else entry for entry in entries]
            return _answered(_ALLOW | {"overwrite": {"Subagents": rewritten}} if rewritten != entries else _ALLOW)
        case "pre-orchestrate", {"toolCall": {"name": "invoke_subagent", "args": dict(args)}}:
            return _answered(_ALLOW | {"overwrite": overwrite} if (overwrite := _unpinned(args)) else _ALLOW)
        case "pre-orchestrate", {"toolCall": {"name": "swarm", "args": {"action": "add", "fork": "coordinator"}}}:
            paths = _state(event, f"swarm_{_text(event, 'rootConversationId', 'conversationId')}")
            match _read(paths).get("coordinatorForks"):
                case int(forks) if forks >= 1:
                    return _answered(_DENY)
                case int(forks):
                    return _answered(_ALLOW, frozendict.fromkeys(paths, {"coordinatorForks": forks + 1}))
                case _:
                    return _answered(_ALLOW, frozendict.fromkeys(paths, {"coordinatorForks": 1}))
        case "pre-orchestrate", _:
            return _answered(_ALLOW)
        case "pre-invocation", {"conversationId": str(conversation), "modelName": str(model)} if (
            conversation
            and model.casefold() not in {"", "auto"}
            and (type(invocation := event.get("invocationNum")) is not int or invocation == 0)
            and not _teamwork(_text(event, "agentName", "subagentName", "agentType"))
        ):
            paths = _state(event, f"model_{conversation}")
            state = _read(paths)
            initial = _text(state, "initial") or model
            match bool(state), initial.casefold() != model.casefold() and not state.get("warned"):
                case False, _:
                    return _answered(frozendict(), frozendict.fromkeys(paths, {"initial": model, "warned": False}))
                case True, True:
                    notice = f"model changed from {initial} to {model} mid-session; verify active model before continuing architectural or functional work"
                    return _answered(frozendict(injectSteps=[{"systemMessage": {"systemMessage": notice}}]), frozendict.fromkeys(paths, {"initial": initial, "warned": True}))
                case _:
                    return _answered(frozendict())
        case "pre-invocation", _:
            return _answered(frozendict())
        case _, {"toolCall": {"name": str(name)}} if name:
            return _answered(_ALLOW)
        case _:
            return _answered(frozendict())


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
