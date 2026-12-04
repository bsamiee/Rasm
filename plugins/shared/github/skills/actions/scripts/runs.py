#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "duckdb", "msgspec"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports GitHub Actions run history, or one run's failures, read through gh."""

from collections import Counter, defaultdict
from datetime import datetime, timedelta
from http import HTTPStatus
import io
from itertools import chain, dropwhile, starmap, takewhile
import math
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Annotated, Literal
from urllib.parse import quote
import zipfile
lazy from collections.abc import Awaitable, Callable, Iterable, Iterator, Mapping, Sequence

import anyio
import cyclopts
from cyclopts import Parameter, validators
import duckdb
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------

type _Conclusion = Literal["success", "failure", "cancelled", "skipped", "timed_out", "neutral", "action_required", "startup_failure", "stale"]

# --- [CONSTANTS] ------------------------------------------------------------------------

_FAILED = frozenset[str]({"failure", "timed_out", "startup_failure"})
_SHOWN = 20
_LISTED = 1000
_STORE = anyio.Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache", "github-actions")
_VARYING = re.compile(r"[0-9a-f]*\d[0-9a-f]*(?:\.\d+)*")
_EVENT = re.compile(r"(?:(?P<partial>Cache hit for restore-key)|(?P<hit>Cache hit for)|(?P<miss>Cache not found for input keys)|(?P<saved>Cache saved with key)): ")
_TABLES = frozendict({
    "runs": """
        SELECT unnest(run), logs, missing, orphans, coalesce(run.head_repository.full_name, '') || ':' || coalesce(run.head_branch, '') AS line, regexp_extract(run.path, '([^/@]+)(@.*)?$', 1) AS workflow
        FROM records
    """,
    "traces": """
        SELECT unnest(traces, max_depth := 2) FROM records
    """,
    "events": """
        SELECT job, unnest(events, max_depth := 2) FROM traces
    """,
    "failures": """
        SELECT job, unnest(failures, max_depth := 2) FROM traces
    """,
    "work": """
        SELECT j.*, r.workflow, r.head_sha AS sha, r.line, epoch(j.completed_at - j.started_at) AS seconds, epoch(j.started_at - j.created_at) AS queue,
               min(j.run_attempt) OVER (PARTITION BY j.run_id) AS opening, epoch(j.created_at - min(j.created_at) OVER (PARTITION BY j.run_id, j.run_attempt)) AS start,
               j.conclusion = 'skipped' AS skipped, NOT skipped AND queue >= -5 AND j.completed_at IS NOT NULL AS ran, coalesce(list_contains(getvariable('failed'), j.conclusion), false) AS failed
        FROM (SELECT unnest(jobs, max_depth := 2) FROM records) j JOIN runs r ON r.id = j.run_id
    """,
    "jobs": """
        WITH spread AS (SELECT f.signature FROM failures f JOIN work w ON w.id = f.job GROUP BY ALL HAVING count(DISTINCT w.line) >= 2 AND count(DISTINCT w.sha) >= 2),
             priced AS (
               SELECT w.id, arg_min(CASE WHEN getvariable('private') THEN s.rate ELSE s.public END, s.rank) AS rate
               FROM work w, unnest(w.labels) AS l(label) JOIN (VALUES
                 (0, 'self-hosted', 0.0, 0.0), (1, 'ubuntu-slim', 0.002, 0.0), (2, 'ubuntu-.+-arm', 0.005, 0.0), (3, 'ubuntu-.+', 0.006, 0.0), (4, 'windows-.+', 0.010, 0.0),
                 (5, 'macos-.+-xlarge', 0.102, 0.102), (6, 'macos-.+-large', 0.077, 0.077), (7, 'macos-.+', 0.062, 0.0)
               ) s(rank, label, rate, public) ON regexp_full_match(l.label, s.label) GROUP BY w.id)
        SELECT w.*, ceil(w.seconds / 60) AS minutes, ceil(w.seconds / 60) * p.rate::DOUBLE AS cost, t.image, t.version,
               EXISTS (FROM events e WHERE e.job = w.id AND e.outcome = 'miss') AS cold,
               w.failed AND EXISTS (FROM work l WHERE l.run_id = w.run_id AND l.name = w.name AND l.run_attempt > w.run_attempt AND l.conclusion = 'success') AS retried,
               w.failed AND EXISTS (FROM failures f JOIN spread USING (signature) WHERE f.job = w.id) AS spread
        FROM work w LEFT JOIN priced p USING (id) LEFT JOIN traces t ON t.job = w.id
    """,
    "spans": """
        SELECT r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion, CASE WHEN any_value(j.opening) = 1 THEN epoch(min(j.created_at) - r.created_at) END AS pending,
               epoch(max(j.completed_at) - min(j.created_at)) AS wall, bool_and(j.conclusion = 'success') AS clean, bool_or(j.failed) AS red, max(j.completed_at) AS ended,
               arg_max(j.name, j.completed_at) AS last
        FROM runs r JOIN jobs j ON j.run_id = r.id AND j.ran AND j.run_attempt = j.opening
        GROUP BY r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion
    """,
})
_SECTIONS = frozendict({
    "window": """
        SELECT strftime(min(created_at), '%Y-%m-%dT%H:%MZ') || '..' || strftime(max(created_at), '%Y-%m-%dT%H:%MZ') AS window,
               count(*) FILTER (run_attempt = 1 AND conclusion = 'success') || '/' || count(*) FILTER (conclusion = 'success' OR list_contains(getvariable('failed'), conclusion)) AS first_attempt,
               (SELECT sum(cost) FROM jobs WHERE ran) AS cost, (SELECT sum(minutes)::BIGINT FROM jobs WHERE ran) AS minutes, (SELECT sum(minutes)::BIGINT FROM jobs WHERE ran AND cost > 0) AS billed,
               (SELECT list({conclusion: conclusion, n: n} ORDER BY n DESC) FROM (SELECT conclusion, count(*) AS n FROM runs GROUP BY ALL)) AS conclusion,
               (SELECT list({gap: gap, n: n, cause: cause}) FROM (
                  SELECT 'logs' AS gap, count(*) AS n, CASE logs WHEN 'unread' THEN '--logs' ELSE logs END AS cause FROM runs WHERE logs <> 'read' GROUP BY ALL
                  UNION ALL FROM (VALUES
                    ('runs', (SELECT count(*) FROM runs r WHERE NOT EXISTS (FROM work w WHERE w.run_id = r.id)), 'nojobs'), ('jobs', (SELECT sum(missing) FROM runs), 'nolog'),
                    ('files', (SELECT sum(orphans) FROM runs), 'nojob'), ('cost', (SELECT count(*) FROM jobs WHERE ran AND cost IS NULL), 'unpriced')) WHERE col1 > 0)) AS gap
        FROM runs
    """,
    "workflows": """
        WITH RECURSIVE decided AS (
               SELECT *, conclusion = 'success' AS green, lag(conclusion = 'success') OVER (PARTITION BY workflow, line ORDER BY created_at) AS before FROM spans WHERE red OR conclusion = 'success'),
             heads AS (
               SELECT h.workflow, epoch((SELECT min(g.updated_at) FROM decided g WHERE g.workflow = h.workflow AND g.line = h.line AND g.green AND (g.id = h.id OR g.created_at > h.created_at)) - h.ended) AS recovery
               FROM decided h WHERE h.red AND coalesce(h.before, true)),
             recoveries AS (SELECT workflow, quantile_cont(recovery, [0.5, 0.9]) AS to_green, count(*) AS red, count(*) FILTER (recovery IS NULL) AS open FROM heads GROUP BY ALL),
             lasts AS (SELECT workflow, list({job: last, n: n} ORDER BY n DESC, last) AS last FROM (SELECT workflow, last, count(*) AS n FROM spans WHERE clean GROUP BY ALL) GROUP BY ALL),
             links AS (SELECT j.run_id, j.id, j.name, j.created_at, j.completed_at FROM jobs j JOIN spans s ON s.id = j.run_id AND s.clean WHERE j.ran AND j.run_attempt = j.opening),
             hop(run_id, id, name, created_at, depth) AS (
               SELECT run_id, arg_max(id, completed_at), arg_max(name, completed_at), arg_max(created_at, completed_at), 0 FROM links GROUP BY run_id
               UNION ALL
               SELECT h.run_id, arg_max(l.id, l.completed_at), arg_max(l.name, l.completed_at), arg_max(l.created_at, l.completed_at), h.depth + 1
               FROM hop h JOIN links l ON l.run_id = h.run_id AND l.created_at < h.created_at AND l.completed_at <= h.created_at + INTERVAL 3 SECONDS GROUP BY h.run_id, h.depth),
             walked AS (SELECT run_id, string_agg(name, ' > ' ORDER BY depth DESC) AS jobs FROM hop GROUP BY ALL),
             paths AS (
               SELECT workflow, list({jobs: jobs, n: n} ORDER BY n DESC, jobs) AS path
               FROM (SELECT s.workflow, w.jobs, count(*) AS n FROM walked w JOIN spans s ON s.id = w.run_id GROUP BY ALL) GROUP BY ALL)
        SELECT workflow, count(*) AS n, quantile_cont(pending, [0.5, 0.9]) AS pending, count(*) FILTER (pending > 60) AS waited, quantile_cont(wall, [0.5, 0.9]) FILTER (clean) AS wall,
               any_value(to_green) AS to_green, any_value(red_) AS red, any_value(open) AS open, any_value(last_) AS last, any_value(path) AS path
        FROM spans LEFT JOIN (SELECT * RENAME (red AS red_) FROM recoveries) USING (workflow) LEFT JOIN (SELECT * RENAME (last AS last_) FROM lasts) USING (workflow) LEFT JOIN paths USING (workflow)
        GROUP BY workflow ORDER BY n DESC, 1
    """,
    "failures": """
        SELECT f.signature, count(*) AS n, count(DISTINCT j.run_id) AS runs, count(DISTINCT j.sha) AS commits, count(DISTINCT j.line) AS branches, count(*) FILTER (j.retried) AS reruns,
               count(DISTINCT j.name) AS jobs, mode(j.name) AS job, min(j.run_id) AS first, max(j.run_id) AS last
        FROM failures f JOIN jobs j ON j.id = f.job WHERE f.signature <> '' GROUP BY f.signature ORDER BY n DESC, 1
    """,
    "jobs": """
        WITH timed AS (
               SELECT workflow, name, min(number) AS number, step, quantile_cont(seconds, [0.5, 0.9]) AS duration
               FROM (SELECT workflow, job AS name, number, regexp_replace(name, '[0-9a-f]{16,}', '*', 'g') AS step, epoch(completed_at - started_at) AS seconds
                     FROM (SELECT workflow, name AS job, unnest(steps, max_depth := 2) FROM jobs WHERE ran AND conclusion = 'success') WHERE conclusion IS DISTINCT FROM 'skipped' AND started_at IS NOT NULL)
               GROUP BY workflow, name, step),
             tails AS (SELECT workflow, name, quantile_cont(seconds, 0.9) AS p90 FROM jobs WHERE ran AND conclusion = 'success' GROUP BY ALL),
             steps AS (SELECT workflow, name, list({number: number, name: step, duration: duration} ORDER BY number) AS step FROM timed JOIN tails USING (workflow, name) WHERE duration[2] >= 0.1 * p90 GROUP BY ALL),
             versions AS (
               SELECT workflow, name, image, version, count(*) AS n, quantile_cont(seconds, [0.5, 0.9]) FILTER (conclusion = 'success') AS duration
               FROM jobs WHERE ran AND version IS NOT NULL GROUP BY workflow, name, image, version QUALIFY count(*) OVER (PARTITION BY workflow, name) >= 2),
             images AS (SELECT workflow, name, list({image: image, version: version, n: n, duration: duration} ORDER BY version) AS image FROM versions GROUP BY ALL)
        SELECT name, CASE WHEN count(*) OVER () > count(*) OVER (PARTITION BY workflow) THEN workflow END AS workflow, string_agg(DISTINCT array_to_string(labels, ','), ';') FILTER (ran) AS runner,
               count(*) FILTER (ran) AS n, quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success') AS duration,
               to_seconds(max(seconds) FILTER (ran AND conclusion = 'success')) AS max, quantile_cont(queue, [0.5, 0.9]) FILTER (ran) AS queue,
               quantile_cont(start, [0.5, 0.9]) FILTER (ran AND run_attempt = opening) AS start, count(*) FILTER (ran AND failed) AS failed, count(*) FILTER (ran AND conclusion = 'cancelled') AS cancelled,
               count(*) FILTER (ran AND (retried OR spread)) AS flaky, count(*) FILTER (skipped AND run_attempt = opening) AS skipped, (sum(minutes) FILTER (ran))::BIGINT AS minutes, sum(cost) FILTER (ran) AS cost,
               any_value(step) AS step, list_filter([{n: count(*) FILTER (ran AND cold), duration: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND cold),
                                 warm: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND NOT cold)}], lambda row: row.n > 0) AS cold,
               any_value(i.image) AS image
        FROM jobs LEFT JOIN steps USING (workflow, name) LEFT JOIN images i USING (workflow, name)
        GROUP BY workflow, name ORDER BY duration[2] DESC NULLS LAST, n DESC, 1
    """,
    "caches": """
        WITH stored AS (SELECT shape, count(*) AS entries, sum(size_in_bytes) AS size, count(*) FILTER (ref <> getvariable('ref')) AS other FROM caches JOIN shapes USING (key) GROUP BY ALL),
             read AS (SELECT shape, count(*) FILTER (outcome = 'hit') AS hit, count(*) FILTER (outcome = 'partial') AS partial, count(*) FILTER (outcome = 'miss') AS miss,
                             count(*) FILTER (outcome = 'saved') AS saved FROM events JOIN shapes USING (key) GROUP BY ALL)
        SELECT shape, entries, replace(format_bytes(size::BIGINT), ' ', '') AS size, other, hit, partial, miss, saved
        FROM stored FULL JOIN read USING (shape) ORDER BY stored.size DESC NULLS LAST, coalesce(miss, 0) + coalesce(partial, 0) DESC, 1
    """,
})

# --- [MODELS] ---------------------------------------------------------------------------


class _Step(msgspec.Struct, frozen=True, gc=False):
    name: str
    number: int
    conclusion: _Conclusion | None = None
    started_at: datetime | None = None
    completed_at: datetime | None = None

    def holds(self, at: datetime | None, /) -> bool:
        return at is None or (self.started_at is not None and self.started_at - timedelta(seconds=1) <= at < (self.completed_at or self.started_at) + timedelta(seconds=2))


class _Job(msgspec.Struct, frozen=True, gc=False):
    id: int
    run_id: int
    run_attempt: int
    name: str
    created_at: datetime
    started_at: datetime
    conclusion: _Conclusion | None = None
    completed_at: datetime | None = None
    labels: tuple[str, ...] = ()
    steps: tuple[_Step, ...] = ()

    @property
    def ran(self) -> tuple[_Step, ...]:
        return tuple(step for step in self.steps if step.conclusion != "skipped" and step.started_at is not None)


class _Owner(msgspec.Struct, frozen=True, gc=False):
    full_name: str


class _Run(msgspec.Struct, frozen=True, gc=False):
    id: int
    name: str
    path: str
    event: str
    head_sha: str
    created_at: datetime
    run_started_at: datetime
    updated_at: datetime
    display_title: str
    html_url: str
    repository: _Owner
    run_attempt: int = 1
    head_branch: str | None = None
    head_repository: _Owner | None = None
    conclusion: _Conclusion | None = None


class _Page(msgspec.Struct, frozen=True, gc=False):
    total_count: int
    workflow_runs: tuple[_Run, ...]


class _Repository(msgspec.Struct, frozen=True, gc=False):
    full_name: str
    default_branch: str
    private: bool


class _Cache(msgspec.Struct, frozen=True, gc=False):
    key: str
    ref: str
    size_in_bytes: int


class _Annotation(msgspec.Struct, frozen=True, gc=False):
    path: str
    start_line: int
    annotation_level: str
    message: str


class _Event(msgspec.Struct, frozen=True, gc=False):
    step: int
    outcome: str
    key: str


class _Failure(msgspec.Struct, frozen=True, gc=False):
    step: int
    signature: str
    lines: tuple[str, ...] = ()
    length: int = 0

    @property
    def block(self) -> tuple[str, ...]:
        return tuple(_VARYING.sub("#", line) for line in self.lines)


class _Trace(msgspec.Struct, frozen=True, gc=False):
    job: int
    events: tuple[_Event, ...] = ()
    failures: tuple[_Failure, ...] = ()
    image: str | None = None
    version: str | None = None


class _Logs(msgspec.Struct, frozen=True, gc=False):
    logs: Literal["read", "expired", "refused", "unread"]
    traces: tuple[_Trace, ...] = ()
    missing: int = 0
    orphans: int = 0


class _Record(_Logs, frozen=True, gc=False, kw_only=True):
    run: _Run
    jobs: tuple[_Job, ...]


# --- [SERVICES] -------------------------------------------------------------------------

_LIMITER = anyio.CapacityLimiter(8)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REPORT]


def _text(value: object, /) -> str:
    match value:
        case None | 0 | "" | []:
            return ""
        case float():
            return f"${value:.2f}"
        case timedelta():
            return f"{timedelta(seconds=round(value.total_seconds()))}"
        case [float(p50), float(p90)]:
            return f"{_text(timedelta(seconds=p50))}/{_text(timedelta(seconds=p90))}" if round(p90) else ""
        case str() if re.search(r'[\s="]', value):
            return msgspec.json.encode(value).decode()
        case _:
            return f"{value}"


def _lines(label: str, row: Mapping[str, object], indent: str = "", /) -> Iterator[str]:
    children = {name: value for name, value in row.items() if isinstance(value, list) and not isinstance(next(iter(value), 0.0), float)}
    (_, reference), *fields = ((name, _text(value)) for name, value in row.items() if name not in children)
    yield indent + " ".join(part for part in (label, reference, *(f"{name}={text}" for name, text in fields if text)) if part)
    for name, held in children.items():
        for child in held:
            yield from _lines(name, child, f"{indent}  ") if isinstance(child, dict) else (f"{indent}  {name}: {child}",)


def _section(label: str, rows: Sequence[Mapping[str, object]], /, **fields: object) -> Iterator[str]:
    yield from _lines(f"{label}:", {"n": f"{len(rows)}", **fields, "cut": len(rows) - _SHOWN if len(rows) > _SHOWN else 0})
    for row in rows[:_SHOWN]:
        yield from _lines("", row, "  ")


# --- [LOGS]


def _stamped(text: str, /) -> Iterator[tuple[datetime | None, str]]:
    for line in text.splitlines():
        clean = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", line)
        stamp = re.match(r"(\d{4}-\d\d-\d\dT[\d:.]+Z) ?", clean)
        yield (datetime.fromisoformat(stamp[1]), clean[stamp.end() :]) if stamp else (None, clean)


def _segmented(job: _Job, text: str, /) -> dict[int, list[str]]:
    texts: dict[int, list[str]] = {step.number: [] for step in job.ran}
    opened = [job.ran[0]]
    depth = 0
    for at, line in _stamped(text):
        depth += line.startswith("##[start-action") - line.startswith("##[end-action")
        if depth == 0 and (line.startswith("##[group]Run ") or line == "Post job cleanup."):
            later = tuple(step for step in job.ran if step.number > opened[-1].number)
            fitting = tuple(step for step in later if step.holds(at))
            opened.append(next((step for step in fitting if step.name == line.removeprefix("##[group]")), next(iter((*fitting, *later, opened[-1])))))
        texts[next((step for step in reversed(opened) if step.holds(at)), opened[-1]).number].append(line)
    return texts


def _keyed(name: str, /) -> str:
    return re.sub(r"[\W_]+", "", name)


def _logs(raw: bytes, jobs: Iterable[_Job], /) -> _Logs:
    named = {_keyed(job.name): job for job in jobs if job.ran and job.created_at - job.started_at <= timedelta(seconds=5)}
    whole: dict[str, str] = {}
    steps: defaultdict[str, dict[int, str]] = defaultdict(dict)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        for member in archive.namelist():
            text = archive.read(member).decode("utf-8", "replace")
            folder, slash, file = member.partition("/")
            if not slash:
                whole[_keyed(folder.partition("_")[2].removesuffix(".txt"))] = text
            elif hit := re.match(r"\d+(?=_)", file):
                steps[_keyed(folder)][int(hit[0])] = text
    found = whole.keys() | steps.keys()
    traces: list[_Trace] = []
    for key, job in ((key, job) for key, job in named.items() if key in found):
        texts = {number: [line for _, line in _stamped(text)] for number, text in steps[key].items()} if key in steps else _segmented(job, whole[key])
        facts = {
            name: value
            for line in takewhile(lambda line: line != "##[endgroup]", dropwhile(lambda line: line != "##[group]Runner Image", texts.get(job.ran[0].number, ())))
            for name, _, value in (line.partition(": "),)
        }
        failures: list[_Failure] = []
        for number, lines in ((step.number, texts.get(step.number, [])) for step in job.ran if step.conclusion in _FAILED):
            opening = lines.index("##[endgroup]") + 1 if lines[:1] and lines[0].startswith("##[group]Run ") and "##[endgroup]" in lines else 0
            last = max((index for index, line in enumerate(lines) if line.startswith("##[error]")), default=len(lines) - 1)
            head = lines[opening : last + 1]
            errors = [line.removeprefix("##[error]") for line in head if line.startswith("##[error]")]
            causes = (
                *(line for line in errors if not re.fullmatch(r"Process completed with exit code \d+\.", line)),
                *(line for line in head if re.match(r"\s*(?:FAIL(?:ED)?\b|ERROR\b|[Ee]rror(?:\[\w+\])?:|thread '.*' panicked)", line)),
                *(line for line in reversed(head) if line.strip() and not line.startswith("##[")),
                *errors,
                "",
            )
            signature = re.sub(r"([(\[]) ", r"\1", " ".join(_VARYING.sub("#", causes[0]).split()))[:120]
            failures.append(_Failure(step=number, signature=signature, lines=tuple(head[-60:]), length=len(head)))
        events = (_Event(step=number, outcome=hit.lastgroup or "", key=re.split(r"[,\s]", line[hit.end() :])[0]) for number, lines in texts.items() for line in lines if (hit := _EVENT.match(line)))
        traces.append(_Trace(job=job.id, events=tuple(events), failures=tuple(failures), image=facts.get("Image"), version=facts.get("Version")))
    return _Logs(logs="read", traces=tuple(traces), missing=len(named.keys() - found), orphans=len(found - named.keys()))


# --- [GITHUB]


def _status(error: subprocess.CalledProcessError, /) -> int:
    hit = re.search(rb"\(HTTP (\d{3})\)", error.stderr)
    return int(hit[1]) if hit else 0


async def _gh(*arguments: str, retries: int = 2) -> bytes:
    try:
        async with _LIMITER:
            return (await anyio.run_process(("gh", "api", *arguments))).stdout
    except subprocess.CalledProcessError as error:
        if not retries or _status(error) < HTTPStatus.INTERNAL_SERVER_ERROR:
            raise
    await anyio.sleep(3 - retries)
    return await _gh(*arguments, retries=retries - 1)


async def _tried[T](call: Awaitable[T], /) -> T | subprocess.CalledProcessError:
    try:
        return await call
    except subprocess.CalledProcessError as error:
        return error


async def _paged[T](decode: Callable[[bytes], list[T]], path: str, items: str, /) -> tuple[T, ...]:
    return tuple(decode(await _gh("-X", "GET", "--paginate", "--jq", f".{items}[]", path, "-F", "per_page=100")))


async def _archived(run: _Run, jobs: Iterable[_Job], attempt: int, /) -> _Logs:
    match await _tried(_gh(f"repos/{run.repository.full_name}/actions/runs/{run.id}/attempts/{attempt}/logs")):
        case subprocess.CalledProcessError() as error:
            return _Logs(logs="expired" if _status(error) in {HTTPStatus.NOT_FOUND, HTTPStatus.GONE} else "refused")
        case raw:
            return _logs(raw, jobs)


async def _record(entry: tuple[_Run, bool], /) -> str:
    run, wanted = entry
    path = _STORE / run.repository.full_name / f"{run.id}.json"
    try:
        kept = msgspec.json.decode(await path.read_bytes(), type=_Record)
    except FileNotFoundError, msgspec.DecodeError:
        kept = None
    same = kept is not None and kept.run.run_attempt == run.run_attempt
    if kept is not None and same and (not wanted or kept.logs in {"read", "expired"}):
        return f"{path}"
    jobs = kept.jobs if kept is not None and same else await _paged(msgspec.json.Decoder(_Job).decode_lines, f"repos/{run.repository.full_name}/actions/runs/{run.id}/jobs?filter=all", "jobs")
    opening = min((job.run_attempt for job in jobs), default=0)
    logs = await _archived(run, (job for job in jobs if job.run_attempt == opening), opening) if wanted and jobs else _Logs(logs="unread" if jobs else "read")
    traces = tuple(msgspec.structs.replace(trace, failures=tuple(_Failure(step=failure.step, signature=failure.signature) for failure in trace.failures)) for trace in logs.traces)
    await path.parent.mkdir(parents=True, exist_ok=True)
    await path.write_bytes(msgspec.json.encode(_Record(run=run, jobs=jobs, logs=logs.logs, traces=traces, missing=logs.missing, orphans=logs.orphans)))
    return f"{path}"


# --- [HISTORY]


def _column(info: msgspec.inspect.Type, /) -> str:
    match info:
        case msgspec.inspect.IntType():
            return "BIGINT"
        case msgspec.inspect.DateTimeType():
            return "TIMESTAMPTZ"
        case msgspec.inspect.VarTupleType(item_type=item):
            return f"{_column(item)}[]"
        case msgspec.inspect.StructType(fields=fields):
            return f"STRUCT({', '.join(f'"{field.encode_name}" {_column(field.type)}' for field in fields)})"
        case msgspec.inspect.UnionType(types=types):
            return _column(next(kind for kind in types if not isinstance(kind, msgspec.inspect.NoneType)))
        case _:
            return "VARCHAR"


async def _history(repo: str, workflow: str, count: int, logs: int, filters: Mapping[str, str], /) -> Iterator[str]:
    repository = msgspec.json.decode(await _gh(f"repos/{repo}"), type=_Repository)
    base = f"repos/{repository.full_name}/actions"

    async def page(number: int, /) -> _Page:
        path = f"{base}/workflows/{quote(workflow, safe='')}/runs" if workflow else f"{base}/runs"
        fields = (part for name, value in filters.items() for part in ("-f", f"{name}={value}"))
        return msgspec.json.decode(await _gh("-X", "GET", path, "-f", "status=completed", "-F", "per_page=100", "-F", f"page={number}", *fields), type=_Page)

    async def listed() -> tuple[tuple[_Run, ...], int]:
        first = await page(1)
        later = await anyio.amap(lambda number: _tried(page(number)), range(2, math.ceil(min(count, first.total_count, _LISTED) / 100) + 1))
        for refusal in (held for held in later if isinstance(held, subprocess.CalledProcessError)):
            raise refusal
        return tuple(run for held in (first, *later) if isinstance(held, _Page) for run in held.workflow_runs)[:count], first.total_count

    found, caches, usage, limit = await anyio.gather(
        _tried(listed()),
        _tried(_paged(msgspec.json.Decoder(_Cache).decode_lines, f"{base}/caches", "actions_caches")),
        _tried(_gh(f"{base}/cache/usage", "--jq", ".active_caches_size_in_bytes")),
        _tried(_gh(f"{base}/cache/storage-limit", "--jq", ".max_cache_size_gb")),
    )
    if isinstance(found, subprocess.CalledProcessError):
        raise found
    runs, total = found
    stored = await anyio.amap(lambda entry: _tried(_record(entry)), ((run, index < logs) for index, run in enumerate(runs)))
    held = sorted([int(path.stem) async for path in (_STORE / repository.full_name).glob("*.json")])
    await anyio.amap(lambda run: (_STORE / repository.full_name / f"{run}.json").unlink(), held[:-_LISTED])
    refused = Counter(("runs", _status(outcome)) for outcome in stored if isinstance(outcome, subprocess.CalledProcessError))
    refused.update((noun, _status(outcome)) for noun, outcome in (("caches", caches), ("usage", usage), ("limit", limit)) if isinstance(outcome, subprocess.CalledProcessError))
    head = {
        "repo": repository.full_name,
        "workflow": workflow,
        **filters,
        "n": len(runs),
        "total": f"{total}{'+' * (total >= _LISTED)}" if total > len(runs) else "",
        "gap": [{"gap": noun, "n": n, "cause": "refused", "status": status} for (noun, status), n in refused.items()],
    }
    files = [outcome for outcome in stored if isinstance(outcome, str)]
    if not files:
        return _lines("runs", head)
    entries = () if isinstance(caches, subprocess.CalledProcessError) else caches
    database = duckdb.connect(config={"TimeZone": "UTC"})
    for name, value in (("failed", sorted(_FAILED)), ("private", repository.private), ("ref", f"refs/heads/{repository.default_branch}")):
        database.execute(f"SET VARIABLE {name} = $1", [value])
    columns = {field.name: _column(msgspec.inspect.type_info(field.type)) for field in msgspec.structs.fields(_Record)}
    database.execute("CREATE TABLE records AS SELECT * FROM read_json($files, columns = $columns)", {"files": files, "columns": columns})
    for name, query in _TABLES.items():
        database.sql(query).create(name)
    database.execute(f"CREATE TABLE caches AS SELECT unnest($1::{_column(msgspec.inspect.type_info(tuple[_Cache, ...]))}, max_depth := 2)", [msgspec.to_builtins(entries)])
    split = {key: re.findall(r"[^-_.:/@]+|[-_.:/@]+", key) for (key,) in database.execute("SELECT key FROM caches UNION SELECT key FROM events").fetchall()}
    shapes = dict.fromkeys(split, "")
    for position in range(max(map(len, split.values()), default=0)):
        values: defaultdict[str, set[str]] = defaultdict(set)
        for key, parts in split.items():
            values[shapes[key]].update(parts[position : position + 1])
        shapes = {key: shape + "".join("*" if len(values[shape]) > 1 and re.search(r"\d", part) else part for part in split[key][position : position + 1]) for key, shape in shapes.items()}
    database.execute("CREATE TABLE shapes AS SELECT unnest($1::VARCHAR[]) AS key, unnest($2::VARCHAR[]) AS shape", [list(shapes), list(shapes.values())])
    size, cap = ("" if isinstance(value, subprocess.CalledProcessError) else value.decode().strip() for value in (usage, limit))
    (_, [window]), *sections, (label, stores) = (
        (label, [dict(zip(found.columns, row, strict=True)) for row in found.fetchall()]) for label, query in _SECTIONS.items() for found in (database.sql(query),)
    )
    return chain(
        _lines("runs", head),
        _lines("window:", window),
        *starmap(_section, sections),
        _section(label, stores, entries=len(entries), size=size and f"{int(size) / 2**30:.1f}GiB", limit=cap and f"{cap}GB"),
    )


# --- [DIAGNOSIS]


async def _diagnosis(repo: str, run_id: str, attempt: str | None, /) -> Iterator[str]:
    base = f"repos/{repo}/actions/runs/{run_id}"
    run = msgspec.json.decode(await _gh(f"{base}/attempts/{attempt}" if attempt is not None else base), type=_Run)
    jobs = await _paged(msgspec.json.Decoder(_Job).decode_lines, f"{base}/attempts/{run.run_attempt}/jobs", "jobs")
    failed = tuple(job for job in jobs if job.conclusion in _FAILED)
    logs, notes = await anyio.gather(_archived(run, jobs, run.run_attempt), anyio.amap(lambda job: _tried(_gh(f"repos/{run.repository.full_name}/check-runs/{job.id}/annotations")), failed))
    traces = {trace.job: trace for trace in logs.traces}
    repeats: defaultdict[tuple[str, ...], list[_Job]] = defaultdict(list)
    for job in failed:
        for failure in traces.get(job.id, _Trace(job=job.id)).failures:
            if failure.lines:
                repeats[failure.block].append(job)
    rows: list[dict[str, object]] = []
    for job, held in zip(failed, notes, strict=True):
        trace = traces.get(job.id, _Trace(job=job.id))
        captured = {failure.step: failure for failure in trace.failures}
        steps: list[dict[str, object]] = []
        for step in (step for step in job.steps if step.conclusion in _FAILED):
            failure = captured.get(step.number, _Failure(step=step.number, signature=""))
            same = repeats.get(failure.block, [job])
            own = same[0] is job
            steps.append({
                "number": step.number,
                "name": step.name,
                "result": step.conclusion,
                "signature": failure.signature,
                "jobs": len(same) if len(same) > 1 else 0,
                "same": "" if own else same[0].name,
                "cut": failure.length - len(failure.lines) if own else 0,
                "log": [line for line in failure.lines if own and line.strip()],
            })
        rows.append({
            "name": job.name,
            "result": job.conclusion,
            "runner": ",".join(job.labels),
            "image": trace.image,
            "version": trace.version,
            "queue": job.started_at - job.created_at,
            "duration": (job.completed_at or job.started_at) - job.started_at,
            "step": steps,
            "annotation": [{"gap": "refused", "status": _status(held)}]
            if isinstance(held, subprocess.CalledProcessError)
            else [
                {"place": f"{note.path}:{note.start_line}", "level": note.annotation_level, "message": note.message.partition("\n")[0]}
                for note in msgspec.json.decode(held, type=tuple[_Annotation, ...])
            ],
        })
    ran = tuple(job for job in jobs if job.conclusion != "skipped")
    first = min((job.created_at for job in ran), default=run.run_started_at)
    head = {
        "id": run.id,
        "name": run.name,
        "result": run.conclusion,
        "attempt": run.run_attempt if run.run_attempt > 1 else 0,
        "event": run.event,
        "branch": run.head_branch,
        "commit": run.head_sha[:9],
        "title": run.display_title,
        "url": run.html_url,
        "pending": first - run.run_started_at,
        "wall": max((job.completed_at or job.started_at for job in ran), default=first) - first,
        "gap": [{"gap": gap, "n": n, "cause": cause} for gap, n, cause in (("logs", 1, logs.logs), ("jobs", logs.missing, "nolog"), ("files", logs.orphans, "nojob")) if n and cause != "read"],
    }
    return chain(
        _lines("run", head),
        _lines("jobs:", {"n": f"{len(jobs)}", **Counter(f"{job.conclusion}" for job in jobs)}),
        _section("failed", rows),
        _section(
            "caches",
            [
                {"job": job.name, "step": event.step, "name": next(step.name for step in job.steps if step.number == event.step), "outcome": event.outcome, "key": event.key}
                for job in jobs
                if job.id in traces
                for event in traces[job.id].events
            ],
        ),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


async def runs(
    target: str = "{owner}/{repo}",
    /,
    *,
    workflow: str = "",
    count: Annotated[int, Parameter(name="--runs", validator=validators.Number(gte=1, lte=_LISTED))] = 100,
    logs: Annotated[int, Parameter(validator=validators.Number(gte=0, lte=_LISTED))] = 50,
    branch: str = "",
    event: str = "",
) -> int:
    """Report a repository's run history, or one run's failures.

    Args:
        target: Repository as owner/name, run id, run URL, or attempt URL, else the working folder's repository.
        workflow: Workflow file name or id.
        count: Newest completed runs.
        logs: Newest runs among them with log archives read.
        branch: Branch of the runs.
        event: Triggering event of the runs.

    Returns:
        Exit status of a refused gh call, else 0.
    """
    filters = {name: value for name, value in (("branch", branch), ("event", event)) if value}
    single = re.fullmatch(r"(?:https://github\.com/(?P<repo>[\w.-]+/[\w.-]+)/actions/runs/)?(?P<run>\d+)(?:/attempts/(?P<attempt>\d+))?(?:/.*)?", target)
    try:
        lines = await (_diagnosis(single["repo"] or "{owner}/{repo}", single["run"], single["attempt"]) if single else _history(target, workflow, count, logs, filters))
    except subprocess.CalledProcessError as error:
        sys.stdout.writelines(f"{line}\n" for line in _lines("failed", {"call": " ".join(error.cmd), "status": _status(error), "reason": error.stderr.decode().strip()}))
        return error.returncode
    sys.stdout.writelines(f"{line}\n" for line in lines)
    return 0


if __name__ == "__main__":
    cyclopts.run(runs)
