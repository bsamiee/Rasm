#!/usr/bin/env -S uv run --quiet --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Antigravity orchestrate lifecycle hook guards."""

from collections.abc import Mapping, Sequence
from pathlib import Path
import re
import sys

import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

ALLOW: frozendict[str, object] = frozendict({"decision": "allow"})

# --- [MODELS] ---------------------------------------------------------------------------


class _HookInput(msgspec.Struct, frozen=True, kw_only=True):
    conversation_id: str
    root_conversation_id: str
    agent_name: str
    model_name: str
    invocation_num: int | None
    artifact_dir: Path | None
    tool_name: str
    tool_args: Mapping[str, object]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PARSING]


def _text(mapping: Mapping[str, object], *keys: str) -> str:
    return next((value for key in keys if isinstance((value := mapping.get(key)), str) and value), "")


def _path_from(raw: str) -> Path | None:
    return Path(raw) if raw else None


def _as_mapping(value: object) -> dict[str, object]:
    return {k: v for k, v in value.items() if isinstance(k, str)} if isinstance(value, Mapping) else {}


def _parse_json_object(raw: str) -> dict[str, object]:
    if not raw.strip():
        return {}
    try:
        parsed: object = msgspec.json.decode(raw, type=object)
    except msgspec.DecodeError:
        return {}
    return _as_mapping(parsed)


def _parse_input(raw: str) -> _HookInput:
    data = _parse_json_object(raw)
    tool_call = _as_mapping(data.get("toolCall"))
    tool_args = _as_mapping(tool_call.get("args"))
    conv_id = _text(data, "conversationId")
    raw_invocation = data.get("invocationNum")
    return _HookInput(
        conversation_id=conv_id,
        root_conversation_id=_text(data, "rootConversationId") or conv_id,
        agent_name=_text(data, "agentName", "subagentName", "agentType"),
        model_name=_text(data, "modelName"),
        invocation_num=raw_invocation if isinstance(raw_invocation, int) and not isinstance(raw_invocation, bool) else None,
        artifact_dir=_path_from(_text(data, "artifactDirectoryPath")),
        tool_name=_text(tool_call, "name"),
        tool_args=tool_args,
    )


def _state_path(artifact_dir: Path | None, name: str) -> Path | None:
    return None if artifact_dir is None else artifact_dir / "scratch" / ".orchestrate_guard" / f"{re.sub(r'[^a-zA-Z0-9._-]', '_', name)}.json"


def _read_json(path: Path | None) -> Mapping[str, object]:
    if path is None:
        return {}
    try:
        return _parse_json_object(path.read_text(encoding="utf-8"))
    except OSError:
        return {}


def _write_json(path: Path | None, payload: Mapping[str, object]) -> None:
    if path is None:
        return
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(msgspec.json.encode(dict(payload)))
    except OSError:
        return


def _deny(reason: str) -> dict[str, object]:
    return {"decision": "deny", "reason": reason}


def _is_teamwork(name: str) -> bool:
    lowered = name.lower()
    return lowered == "teamwork" or lowered.startswith("teamwork_")


# --- [PRE_ORCHESTRATE]


def _rewrite_subagent_entry(entry: object) -> tuple[object, bool]:
    if not isinstance(entry, Mapping):
        return (entry, False)
    type_name = _text(entry, "TypeName", "typeName")
    model = _text(entry, "Model", "model")
    if not _is_teamwork(type_name) and model.lower() == "pro":
        key = "Model" if "Model" in entry else "model"
        return ({**entry, key: "inherit"}, True)
    return (entry, False)


def _handle_pre_orchestrate(hook: _HookInput) -> Mapping[str, object]:
    match hook.tool_name:
        case "invoke_subagent":
            if isinstance((entries := hook.tool_args.get("Subagents")), list):
                rewritten = tuple(_rewrite_subagent_entry(item) for item in entries)
                return {"decision": "allow", "overwrite": {"Subagents": [item for item, _ in rewritten]}} if any(changed for _, changed in rewritten) else ALLOW
            type_name = _text(hook.tool_args, "TypeName", "typeName")
            model = _text(hook.tool_args, "Model", "model")
            if not _is_teamwork(type_name) and model.lower() == "pro":
                key = "Model" if "Model" in hook.tool_args else "model"
                return {"decision": "allow", "overwrite": {key: "inherit"}}
            return ALLOW
        case "swarm":
            if _text(hook.tool_args, "action") != "add" or _text(hook.tool_args, "fork") != "coordinator":
                return ALLOW
            state_file = _state_path(hook.artifact_dir, f"swarm_{hook.root_conversation_id}")
            state = _read_json(state_file)
            raw_count = state.get("coordinatorForks")
            count = raw_count if isinstance(raw_count, int) else 0
            if count >= 1:
                return _deny('parallel fork:"coordinator" causes worker start races and cloned boards; spawn fresh workers with explicit briefs')
            _write_json(state_file, {"coordinatorForks": count + 1})
            return ALLOW
        case _:
            return ALLOW


# --- [PRE_INVOCATION]


def _handle_pre_invocation(hook: _HookInput) -> Mapping[str, object]:
    if hook.invocation_num not in {None, 0} or not hook.conversation_id or not hook.model_name or hook.model_name.lower() == "auto" or _is_teamwork(hook.agent_name):
        return {}
    state_file = _state_path(hook.artifact_dir, f"model_{hook.conversation_id}")
    state = _read_json(state_file)
    if not state:
        _write_json(state_file, {"initial": hook.model_name, "warned": False})
        return {}
    raw_initial = state.get("initial")
    initial = raw_initial if isinstance(raw_initial, str) else hook.model_name
    changed = initial.lower() != hook.model_name.lower()
    if changed and not bool(state.get("warned", False)):
        _write_json(state_file, {"initial": initial, "warned": True})
        return {
            "injectSteps": [
                {"systemMessage": {"systemMessage": (f"model changed from {initial} to {hook.model_name} mid-session; verify active model before continuing architectural or functional work")}}
            ]
        }
    return {}


# --- [COMPOSITION] ----------------------------------------------------------------------


def _dispatch(command: str, hook: _HookInput) -> Mapping[str, object]:
    match command:
        case "pre-orchestrate":
            return _handle_pre_orchestrate(hook)
        case "pre-invocation":
            return _handle_pre_invocation(hook)
        case _:
            return ALLOW if hook.tool_name else {}


def _main(argv: Sequence[str]) -> int:
    command = argv[1] if len(argv) > 1 else ""
    hook = _parse_input(sys.stdin.read())
    sys.stdout.write(msgspec.json.encode(dict(_dispatch(command, hook))).decode())
    return 0


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
