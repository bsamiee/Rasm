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
import shlex
import shutil
import subprocess
import sys

import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

ALLOW: frozendict[str, object] = frozendict({"decision": "allow"})
BANNED_LIB_DIRS: frozenset[str] = frozenset({"utils", "helpers", "common", "misc", "drivers", "types", "testing"})
SOURCE_SUFFIXES: frozenset[str] = frozenset({".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".swift", ".py", ".pyi", ".cs", ".rs", ".cpp", ".cc", ".mm", ".h", ".hpp", ".metal"})
AST_GREP_SUFFIXES: frozenset[str] = frozenset({
    ".cs",
    ".swift",
    ".ts",
    ".tsx",
    ".mts",
    ".cts",
    ".js",
    ".jsx",
    ".mjs",
    ".cjs",
    ".py",
    ".py3",
    ".pyi",
    ".yml",
    ".yaml",
    ".json",
    ".sh",
    ".bash",
    ".zsh",
    ".java",
})
OXLINT_SUFFIXES: frozenset[str] = frozenset({".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"})
PYTHON_SUFFIXES: frozenset[str] = frozenset({".py", ".pyi"})
READONLY_PROGRAMS: frozenset[str] = frozenset({"rg", "fd", "ls", "wc", "head", "tail", "jq", "yq", "cat", "stat", "file"})
READONLY_GIT_SUBCOMMANDS: frozenset[str] = frozenset({"ls-files", "status", "diff", "show", "log", "rev-parse", "branch"})
GIT_VALUE_FLAGS: frozenset[str] = frozenset({"-C", "-c", "--git-dir", "--work-tree"})
MUTATING_GIT_BRANCH_FLAGS: frozenset[str] = frozenset({"-d", "-D", "-m", "-M", "-c", "-C", "--delete", "--move", "--copy"})
MUTATING_AST_GREP_FLAGS: frozenset[str] = frozenset({"-U", "--update-all", "-i", "--interactive"})
SHELL_METACHAR_PATTERN: re.Pattern[str] = re.compile(r"&&|\|\||[;|><`\n]|\$\(")
SUPPRESSION_PATTERN: re.Pattern[str] = re.compile(r"oxlint-disable|eslint-disable|@ts-ignore|swiftlint:disable|#\s*noqa|#\[allow\(")
DONE_PATTERN: re.Pattern[str] = re.compile(r"^\[done\](?=$|\s|[:\-—])", re.IGNORECASE)
MENTION_PATTERN: re.Pattern[str] = re.compile(r"(?:^|[\s(\[])(?:@[a-z0-9][a-z0-9_-]*|@#[a-z][a-z0-9-]*)(?=$|[\s.,:;!?)\]])", re.IGNORECASE)
MAX_FINDING_LINES: int = 25

# --- [MODELS] ---------------------------------------------------------------------------


class _HookInput(msgspec.Struct, frozen=True, kw_only=True):
    conversation_id: str
    root_conversation_id: str
    agent_name: str
    model_name: str
    artifact_dir: Path | None
    cwd: Path | None
    tool_name: str
    tool_args: Mapping[str, object]
    result_text: str
    continuation_active: bool
    termination_reason: str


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
    raw_result = data.get("result")
    return _HookInput(
        conversation_id=conv_id,
        root_conversation_id=_text(data, "rootConversationId") or conv_id,
        agent_name=_text(data, "agentName"),
        model_name=_text(data, "modelName"),
        artifact_dir=_path_from(_text(data, "artifactDirectoryPath")),
        cwd=_path_from(_text(data, "cwd")),
        tool_name=_text(tool_call, "name"),
        tool_args=tool_args,
        result_text=raw_result if isinstance(raw_result, str) else "",
        continuation_active=bool(data.get("continuationActive", False)),
        termination_reason=_text(data, "terminationReason"),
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


def _run_tool(argv: Sequence[str], cwd: Path) -> tuple[int, str]:
    if shutil.which(argv[0]) is None:
        return (0, "")
    try:
        completed = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=6, check=False)
    except OSError, subprocess.SubprocessError:
        return (0, "")
    return (completed.returncode, "\n".join(part for part in (completed.stdout.strip(), completed.stderr.strip()) if part))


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
    if not hook.conversation_id or not hook.model_name or _is_teamwork(hook.agent_name):
        return {}
    state_file = _state_path(hook.artifact_dir, f"model_{hook.conversation_id}")
    state = _read_json(state_file)
    if not state:
        _write_json(state_file, {"initial": hook.model_name, "warned": False})
        return {}
    raw_initial = state.get("initial")
    initial = raw_initial if isinstance(raw_initial, str) else hook.model_name
    downgraded = "neon" in initial.lower() and "hydrogen" in hook.model_name.lower()
    if downgraded and not bool(state.get("warned", False)):
        _write_json(state_file, {"initial": initial, "warned": True})
        return {
            "injectSteps": [
                {"systemMessage": {"systemMessage": (f"model changed from {initial} to {hook.model_name} mid-session; verify active model before continuing architectural or functional work")}}
            ]
        }
    return {}


# --- [SHELL_GUARDS]


def _git_subcommand(parts: Sequence[str]) -> tuple[str, tuple[str, ...]]:
    match tuple(parts):
        case (flag, _, *rest) if flag in GIT_VALUE_FLAGS:
            return _git_subcommand(rest)
        case (flag, *rest) if flag.startswith("-"):
            return _git_subcommand(rest)
        case (subcmd, *rest):
            return (subcmd, tuple(rest))
        case _:
            return ("", ())


def _is_readonly_command(command: str) -> bool:
    if not command.strip() or SHELL_METACHAR_PATTERN.search(command):
        return False
    try:
        parts = tuple(shlex.split(command))
    except ValueError:
        return False
    match parts:
        case (head, *rest):
            match Path(head).name:
                case program if program in READONLY_PROGRAMS:
                    return True
                case "ast-grep":
                    return not any(arg in MUTATING_AST_GREP_FLAGS for arg in rest)
                case "git":
                    subcmd, args = _git_subcommand(rest)
                    return subcmd in READONLY_GIT_SUBCOMMANDS and (subcmd != "branch" or not any(flag in MUTATING_GIT_BRANCH_FLAGS for flag in args))
                case _:
                    return False
        case _:
            return False


def _handle_plan_critic_shell(hook: _HookInput) -> Mapping[str, object]:
    if hook.agent_name != "plan-critic":
        return ALLOW
    command = _text(hook.tool_args, "CommandLine", "commandLine")
    return ALLOW if _is_readonly_command(command) else _deny("plan-critic allows read-only inspection commands alone")


def _handle_command_safety(hook: _HookInput) -> Mapping[str, object]:
    command = _text(hook.tool_args, "CommandLine", "commandLine")
    if not command:
        return ALLOW
    try:
        parts = shlex.split(command)
    except ValueError:
        parts = command.split()
    has_metal = any(Path(item).name == "metal" for item in parts)
    has_analyze = "--analyze" in parts
    has_config = any(item == "--config" or item.startswith("--config=") for item in parts)
    return (
        _deny("run metal static analysis via hk check --step metal-analyze or pass --config .config/xcode/metal.cfg to prevent root plist files")
        if has_metal and has_analyze and not has_config
        else ALLOW
    )


# --- [POST_EDIT]


def _is_lone_mini_folder(target: Path, parts: tuple[str, ...]) -> bool:
    if len(parts) <= 4 or target.suffix not in SOURCE_SUFFIXES or target.stem.lower() != target.parent.name.lower():
        return False
    try:
        children = tuple(target.parent.iterdir())
    except OSError:
        return False
    return not any(child.is_dir() for child in children) and sum(child.is_file() and child.suffix in SOURCE_SUFFIXES for child in children) == 1


def _layout_findings(target: Path, workspace: Path) -> tuple[str, ...]:
    try:
        rel = target.resolve().relative_to(workspace.resolve())
    except ValueError:
        return ()
    parts = rel.parts
    in_libs = len(parts) >= 3 and parts[0] == "libs"
    banned = tuple(segment for segment in parts[1:-1] if segment.lower() in BANNED_LIB_DIRS) if in_libs else ()
    return tuple(
        item
        for item in (
            f"layout: root scratch file {rel}" if len(parts) == 1 and target.suffix in {".plist", ".sh"} else "",
            f"layout: banned folder segment {banned[0]} in {rel}" if banned else "",
            f"layout: 1-file mini-folder {rel}" if in_libs and _is_lone_mini_folder(target, parts) else "",
        )
        if item
    )


def _linter_commands(target: Path, workspace: Path) -> tuple[tuple[str, ...], ...]:
    suffix = target.suffix.lower()
    candidates: tuple[tuple[bool, tuple[str, ...]], ...] = (
        ((workspace / "sgconfig.yml").is_file() and suffix in AST_GREP_SUFFIXES, ("ast-grep", "scan", "--report-style", "short", str(target))),
        (suffix in OXLINT_SUFFIXES and (workspace / ".config" / "oxlint.config.ts").is_file(), ("oxlint", "--config", ".config/oxlint.config.ts", "--format", "unix", str(target))),
        (suffix == ".swift" and (workspace / ".config" / "swiftlint.yml").is_file(), ("swiftlint", "lint", "--quiet", "--config", ".config/swiftlint.yml", str(target))),
        (suffix in PYTHON_SUFFIXES, ("ruff", "check", "--output-format", "concise", str(target))),
    )
    return tuple(argv for enabled, argv in candidates if enabled)


def _record_edit(hook: _HookInput, target: Path) -> None:
    if not hook.conversation_id or hook.artifact_dir is None:
        return
    state_file = _state_path(hook.artifact_dir, f"edits_{hook.conversation_id}")
    state = _read_json(state_file)
    raw_paths = state.get("paths")
    existing = tuple(item for item in raw_paths if isinstance(item, str)) if isinstance(raw_paths, list) else ()
    updated = sorted({*existing, str(target.resolve())})
    _write_json(state_file, {"paths": updated})


def _handle_post_edit(hook: _HookInput) -> Mapping[str, object]:
    raw_path = _text(hook.tool_args, "Path", "path", "TargetFile", "file_path")
    if not raw_path:
        return {}
    workspace = hook.cwd or Path.cwd()
    target = Path(raw_path) if Path(raw_path).is_absolute() else (workspace / raw_path)
    if not target.is_file():
        return {}
    _record_edit(hook, target)
    all_lines = (
        *_layout_findings(target, workspace),
        *(line for argv in _linter_commands(target, workspace) for code, output in (_run_tool(argv, workspace),) if code != 0 and output for line in output.splitlines() if line.strip()),
    )
    if not all_lines:
        return {}
    suffix = f"\n... ({len(all_lines) - MAX_FINDING_LINES} more lines)" if len(all_lines) > MAX_FINDING_LINES else ""
    report = "[orchestrate:lint]\n" + "\n".join(all_lines[:MAX_FINDING_LINES]) + suffix
    return {"overwriteResult": f"{hook.result_text}\n\n{report}" if hook.result_text else report}


# --- [STOP_HYGIENE]


def _untracked_root_plists(workspace: Path) -> tuple[str, ...]:
    code, output = _run_tool(("git", "status", "--porcelain", "--", "*.plist"), workspace)
    return tuple(line[3:].strip() for line in output.splitlines() if line.startswith("?? ")) if code == 0 and output else ()


def _added_suppressions(workspace: Path, edited_paths: Sequence[str]) -> tuple[str, ...]:
    existing = tuple(path for path in edited_paths if Path(path).is_file())
    if not existing:
        return ()
    code, output = _run_tool(("git", "diff", "-U0", "--", *existing), workspace)
    if code != 0 or not output:
        return ()
    return tuple(line[1:].strip() for line in output.splitlines() if line.startswith("+") and not line.startswith("+++") and SUPPRESSION_PATTERN.search(line))


def _is_done_post(line: str) -> bool:
    entry = _parse_json_object(line)
    text = entry.get("text")
    return entry.get("agent") == "coordinator" and isinstance(text, str) and bool(DONE_PATTERN.search(text.strip())) and not MENTION_PATTERN.search(text)


def _unkilled_workers_after_done(artifact_dir: Path | None) -> tuple[str, ...]:
    if artifact_dir is None:
        return ()
    swarm_dir = artifact_dir / ".system_generated" / "swarm"
    try:
        board_text = (swarm_dir / "board.jsonl").read_text(encoding="utf-8")
    except OSError:
        return ()
    if not any(_is_done_post(line) for line in board_text.splitlines()):
        return ()
    parsed = _read_json(swarm_dir / "members.json")
    members = _as_mapping(parsed.get("members"))
    return tuple(
        name
        for name, info in members.items()
        if isinstance(info, Mapping) and info.get("role") != "coordinator" and not re.fullmatch(r"monitor(?:-\d+)?", name) and not bool(info.get("killed", False))
    )


def _handle_stop_hygiene(hook: _HookInput) -> Mapping[str, object]:
    if hook.continuation_active or hook.termination_reason != "NO_TOOL_CALL":
        return {}
    workspace = hook.cwd or Path.cwd()
    state = _read_json(_state_path(hook.artifact_dir, f"edits_{hook.conversation_id}"))
    raw_paths = state.get("paths")
    edited = tuple(item for item in raw_paths if isinstance(item, str)) if isinstance(raw_paths, list) else ()
    plists = _untracked_root_plists(workspace)
    suppressions = _added_suppressions(workspace, edited)
    unkilled = _unkilled_workers_after_done(hook.artifact_dir)
    reasons = tuple(
        part
        for part in (
            f"untracked root plist files: {', '.join(plists)}" if plists else "",
            f"added lint suppressions in edited files: {'; '.join(suppressions[:5])}" if suppressions else "",
            f"unkilled swarm task workers after [done]: {', '.join(unkilled)}" if unkilled else "",
        )
        if part
    )
    return {"decision": "continue", "reason": " | ".join(reasons)} if reasons else {}


# --- [COMPOSITION] ----------------------------------------------------------------------


def _dispatch(command: str, hook: _HookInput) -> Mapping[str, object]:
    match command:
        case "pre-orchestrate":
            return _handle_pre_orchestrate(hook)
        case "pre-invocation":
            return _handle_pre_invocation(hook)
        case "plan-critic-shell":
            return _handle_plan_critic_shell(hook)
        case "command-safety":
            return _handle_command_safety(hook)
        case "post-edit":
            return _handle_post_edit(hook)
        case "stop-hygiene":
            return _handle_stop_hygiene(hook)
        case _:
            return ALLOW if command.startswith("pre-") else {}


def _main(argv: Sequence[str]) -> int:
    command = argv[1] if len(argv) > 1 else ""
    hook = _parse_input(sys.stdin.read())
    sys.stdout.write(msgspec.json.encode(dict(_dispatch(command, hook))).decode())
    return 0


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
