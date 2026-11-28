#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "duckdb", "expression", "msgspec"]
#
# [tool.ty.environment]
# python-platform = "all"
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reads GitHub Actions run history through gh into duckdb and reports waits, critical paths, failure signatures, job and step percentiles, cost, cache outcomes, and cold jobs, or one run's failures."""

from collections import Counter
from datetime import datetime
from enum import auto, Enum, StrEnum
from functools import cache, partial, reduce
from http import HTTPStatus
import io
from itertools import dropwhile, groupby, islice, takewhile
import math
import os
from pathlib import Path
import re
import sys
from typing import Annotated
from urllib.parse import quote
import zipfile
lazy from collections.abc import Callable, Iterable, Iterator, Sequence

import anyio
from cyclopts import App, Parameter, Token, validators
import duckdb
from expression import Error, NOTHING, Nothing, Ok, Option, option, Result, Some
from expression.extra.result import catch
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class _Conclusion(StrEnum):
    SUCCESS = auto()
    FAILURE = auto()
    CANCELLED = auto()
    SKIPPED = auto()
    TIMED_OUT = auto()
    NEUTRAL = auto()
    ACTION_REQUIRED = auto()
    STARTUP_FAILURE = auto()
    STALE = auto()


class _Outcome(StrEnum):
    HIT = auto()
    PARTIAL = auto()
    MISS = auto()
    SAVED = auto()


class _Logs(StrEnum):
    READ = auto()
    EXPIRED = auto()
    REFUSED = auto()
    UNREAD = auto()

    @property
    def settled(self) -> bool:
        return self in {_Logs.READ, _Logs.EXPIRED}

    @property
    def cause(self) -> str:
        return "--logs" if self is _Logs.UNREAD else f"{self}"

    @property
    def line(self) -> str:
        return "cut" if self is _Logs.UNREAD else "gap"


class _Visibility(StrEnum):
    PUBLIC = auto()
    PRIVATE = auto()
    INTERNAL = auto()


class _Sku(Enum):
    SELF_HOSTED = (r"self-hosted", 0.0, 0.0)
    LINUX_SLIM = (r"ubuntu-slim", 0.002, 0.0)
    LINUX_ARM = (r"ubuntu-.+-arm", 0.005, 0.0)
    LINUX = (r"ubuntu-.+", 0.006, 0.0)
    WINDOWS_ARM = (r"windows-.+-arm", 0.010, 0.0)
    WINDOWS = (r"windows-.+", 0.010, 0.0)
    MACOS_XL = (r"macos-.+-xlarge", 0.102, 0.102)
    MACOS_L = (r"macos-.+-large", 0.077, 0.077)
    MACOS = (r"macos-.+", 0.062, 0.0)

    def __init__(self, pattern: str, rate: float, public: float) -> None:
        self.pattern, self.rate, self.public = pattern, rate, public


# --- [CONSTANTS] ------------------------------------------------------------------------

_PAGE = 100
_CALLS = 8
_RETRIES = 2
_SHOWN = 20
_MODES = 3
_SHARE = 0.1
_WAITED = 60
_LOGGED = 60
_WIDTH = 120
_CAP = 1000
_COPIED = 5
_HOP = 3
_FAILED = frozenset({_Conclusion.FAILURE, _Conclusion.TIMED_OUT, _Conclusion.STARTUP_FAILURE})
_EXPIRED = frozenset({HTTPStatus.NOT_FOUND, HTTPStatus.GONE})
_OUTCOMES = frozendict({"Cache hit for": _Outcome.HIT, "Cache hit for restore-key": _Outcome.PARTIAL, "Cache not found for input keys": _Outcome.MISS, "Cache saved with key": _Outcome.SAVED})
_EVENT = re.compile(rf"^(?P<outcome>{'|'.join(map(re.escape, sorted(_OUTCOMES, key=len, reverse=True)))}): (?P<key>[^,\s]+)")
_ESCAPE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_STAMP = re.compile(r"^(?P<at>\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?Z ?")
_EXITED = re.compile(r"Process completed with exit code \d+\.")
_FAULT = re.compile(r"^\s*(?:FAIL(?:ED)?\b|ERROR\b|[Ee]rror(?:\[\w+\])?:|thread '.*' panicked)")
_VARYING = re.compile(r"[0-9a-f]*\d[0-9a-f]*(?:\.\d+)*")
_SEGMENT = re.compile(r"[^-_.:/@]+|[-_.:/@]+")
_DIGIT = re.compile(r"\d")
_PADDED = re.compile(r"([(\[]) ")
_ALPHANUMERIC = re.compile(r"[\W_]+")
_NUMBERED = re.compile(r"(?P<number>\d+)_")
_QUOTED = re.compile(r'[\s="]')
_STATUS = re.compile(r"\(HTTP (?P<status>\d{3})\)")
_URL = re.compile(r"https://github\.com/(?P<repo>[\w.-]+/[\w.-]+)/actions/runs/(?P<run>\d+)(?:/attempts/(?P<attempt>\d+))?(?:/.*)?")
_REPO = re.compile(r"[\w.-]+/[\w.-]+")
_CURRENT = "{owner}/{repo}"
_STORE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "github-actions"

# --- [MODELS] ---------------------------------------------------------------------------


class _Step(msgspec.Struct, frozen=True, gc=False):
    name: str
    number: int
    conclusion: _Conclusion | None = None
    started_at: datetime | None = None
    completed_at: datetime | None = None

    def holds(self, second: int | None, /) -> bool:
        match second, self.started_at, self.completed_at or self.started_at:
            case None, _, _:
                return True
            case int(), datetime() as start, datetime() as end:
                return start.timestamp() - 1 <= second <= end.timestamp() + 1
            case _:
                return False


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
    def key(self) -> str:
        return _ALPHANUMERIC.sub("", self.name)

    @property
    def ran(self) -> tuple[_Step, ...]:
        return tuple(step for step in self.steps if step.conclusion is not _Conclusion.SKIPPED and step.started_at is not None)

    @property
    def copied(self) -> bool:
        return self.created_at.timestamp() - self.started_at.timestamp() > _COPIED

    @property
    def seconds(self) -> float:
        return (self.completed_at or self.started_at).timestamp() - self.started_at.timestamp()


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
    visibility: _Visibility


class _Cache(msgspec.Struct, frozen=True, gc=False):
    key: str
    ref: str
    size_in_bytes: int


class _Usage(msgspec.Struct, frozen=True, gc=False):
    active_caches_size_in_bytes: int
    active_caches_count: int


class _Limit(msgspec.Struct, frozen=True, gc=False):
    max_cache_size_gb: int


class _Annotation(msgspec.Struct, frozen=True, gc=False):
    path: str
    start_line: int
    annotation_level: str
    message: str


class _Event(msgspec.Struct, frozen=True, gc=False):
    step: int
    outcome: _Outcome
    key: str


class _Failure(msgspec.Struct, frozen=True, gc=False):
    step: int
    signature: str
    lines: tuple[str, ...] = ()
    length: int = 0


class _Trace(msgspec.Struct, frozen=True, gc=False):
    job: int
    events: tuple[_Event, ...] = ()
    failures: tuple[_Failure, ...] = ()
    image: str | None = None
    version: str | None = None


class _Archive(msgspec.Struct, frozen=True, gc=False):
    traces: frozendict[int, _Trace]
    missing: int
    orphans: int


class _Record(msgspec.Struct, frozen=True, gc=False):
    run: _Run
    jobs: tuple[_Job, ...]
    logs: _Logs
    traces: tuple[_Trace, ...] = ()
    missing: int = 0
    orphans: int = 0


class _Fault(msgspec.Struct, frozen=True, gc=False):
    call: str
    reason: str
    code: int
    status: int | None = None


class _Scope(msgspec.Struct, frozen=True, gc=False):
    workflow: str | None
    runs: int
    logs: int
    branch: str | None
    event: str | None

    @property
    def filters(self) -> tuple[tuple[str, str], ...]:
        return tuple((name, value) for name, value in (("branch", self.branch), ("event", self.event)) if value is not None)


class _History(msgspec.Struct, frozen=True, gc=False):
    repo: Option[str] = NOTHING

    @property
    def subject(self) -> str:
        return f"runs {self.repo.default_value(_CURRENT)}"


class _Single(msgspec.Struct, frozen=True, gc=False):
    repo: Option[str]
    run: int
    attempt: Option[int]

    @property
    def subject(self) -> str:
        return f"run {self.run}"


class _Window(msgspec.Struct, frozen=True, gc=False):
    repository: _Repository
    scope: _Scope
    total: int
    listed: int
    refused: tuple[_Fault, ...]
    caches: Result[tuple[_Cache, ...], _Fault]
    usage: Result[_Usage, _Fault]
    limit: Result[_Limit, _Fault]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _duration(seconds: float | None, /) -> str | None:
    match seconds:
        case None:
            return None
        case _:
            hours, rest = divmod(round(seconds), 3600)
            return f"{hours}h{rest // 60:02d}m" if hours else f"{rest // 60}m{rest % 60:02d}s" if rest >= 60 else f"{rest}s"


def _pair(values: Sequence[float] | None, /) -> str | None:
    match values:
        case [p50, p90] if round(p90):
            return f"{_duration(p50)}/{_duration(p90)}"
        case _:
            return None


def _money(amount: float | None, /) -> str | None:
    return None if amount is None else f"${amount:.2f}"


def _ref(text: str | None, /) -> str | None:
    return None if text is None else msgspec.json.encode(text).decode() if not text or _QUOTED.search(text) else text


def _row(reference: str, /, **fields: object) -> str:
    return " ".join((reference, *(f"{label}={value}" for label, value in fields.items() if value not in {None, "", 0})))


def _cut(indent: str, noun: str, total: int, limit: int, /) -> Iterator[str]:
    if total > limit:
        yield f"{indent}cut: {_row(noun, n=total - limit, cause='rows')}"


def _counts(pairs: Iterable[tuple[str, int]], /) -> str:
    return " ".join(f"{name}={count}" for name, count in pairs)


def _decoded[T](decode: Callable[[bytes], T], arguments: tuple[str, ...], raw: bytes, /) -> Result[T, _Fault]:
    try:
        return Ok(decode(raw))
    except msgspec.DecodeError as error:
        return Error(_Fault(call=" ".join(arguments), reason=f"{error}", code=os.EX_DATAERR))


@cache
def _second(stamp: str, /) -> int:
    return int(datetime.fromisoformat(f"{stamp}+00:00").timestamp())


def _stamped(text: str, /) -> tuple[tuple[int | None, str], ...]:
    return tuple((_second(hit["at"]), clean[hit.end() :]) if (hit := _STAMP.match(clean := _ESCAPE.sub("", raw))) else (None, clean) for raw in text.splitlines())


def _opened(ran: tuple[_Step, ...], last: _Step, second: int | None, name: str, /) -> _Step:
    later = tuple(step for step in ran if step.number > last.number)
    fitting = tuple(step for step in later if step.holds(second))
    return next((step for step in fitting if step.name == name), next(iter(fitting), next(iter(later), last)))


def _segmented(job: _Job, lines: Sequence[tuple[int | None, str]], /) -> frozendict[int, tuple[str, ...]]:
    ran = job.ran
    if not ran:
        return frozendict()
    texts: dict[int, list[str]] = {step.number: [] for step in ran}
    opened = [ran[0]]
    depth = 0
    for second, text in lines:
        depth += text.startswith("##[start-action") - text.startswith("##[end-action")
        if depth == 0 and (text.startswith("##[group]Run ") or text == "Post job cleanup."):
            opened.append(_opened(ran, opened[-1], second, text.removeprefix("##[group]")))
        texts[next((step for step in reversed(opened) if step.holds(second)), opened[-1]).number].append(text)
    return frozendict({number: tuple(lines) for number, lines in texts.items()})


def _failure(number: int, lines: tuple[str, ...], /) -> _Failure:
    opening = next((index + 1 for index, line in enumerate(lines) if line == "##[endgroup]"), 0) if lines[:1] and lines[0].startswith("##[group]Run ") else 0
    last = max((index for index, line in enumerate(lines) if line.startswith("##[error]")), default=len(lines) - 1)
    head = lines[opening : last + 1]
    errors = tuple(line.removeprefix("##[error]") for line in head if line.startswith("##[error]"))
    cause = (
        option
        .of_optional(next((error for error in errors if not _EXITED.fullmatch(error)), None))
        .or_else_with(lambda: option.of_optional(next((line for line in head if _FAULT.match(line)), None)))
        .or_else_with(lambda: option.of_optional(next((line for line in reversed(head) if line.strip() and not line.startswith("##[")), None)))
        .default_value(next(iter(errors), ""))
    )
    return _Failure(step=number, signature=_PADDED.sub(r"\1", " ".join(_VARYING.sub("#", cause).split()))[:_WIDTH], lines=head[-_LOGGED:], length=len(head))


def _trace(job: _Job, texts: frozendict[int, tuple[str, ...]], /) -> _Trace:
    setup = texts.get(next((step.number for step in job.ran), 0), ())
    group = takewhile(lambda line: line != "##[endgroup]", islice(dropwhile(lambda line: line != "##[group]Runner Image", setup), 1, None))
    facts = {name: value for name, _, value in (line.partition(": ") for line in group)}
    return _Trace(
        job=job.id,
        events=tuple(_Event(step=number, outcome=_OUTCOMES[hit["outcome"]], key=hit["key"]) for number, lines in texts.items() for line in lines if (hit := _EVENT.match(line))),
        failures=tuple(_failure(step.number, texts.get(step.number, ())) for step in job.ran if step.conclusion in _FAILED),
        image=facts.get("Image"),
        version=facts.get("Version"),
    )


def _archive(raw: bytes, jobs: Iterable[_Job], /) -> _Archive:
    named = {job.key: job for job in jobs if job.ran and not job.copied}
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        parts = tuple((member, *member.partition("/")) for member in archive.namelist())
        tops = {_ALPHANUMERIC.sub("", folder.partition("_")[2].removesuffix(".txt")): member for member, folder, slash, _ in parts if not slash}
        numbered = sorted((_ALPHANUMERIC.sub("", folder), int(hit["number"]), member) for member, folder, slash, file in parts if slash and (hit := _NUMBERED.match(file)))
        steps = {key: {number: member for _, number, member in group} for key, group in groupby(numbered, key=lambda entry: entry[0])}
        read: Callable[[str], str] = lambda member: archive.read(member).decode("utf-8", "replace")
        texts = {
            key: frozendict({number: tuple(text for _, text in _stamped(read(member))) for number, member in steps[key].items()}) if key in steps else _segmented(named[key], _stamped(read(tops[key])))
            for key in named.keys() & (tops.keys() | steps.keys())
        }
    return _Archive(
        traces=frozendict({named[key].id: _trace(named[key], text) for key, text in texts.items()}), missing=len(named) - len(texts), orphans=len((tops.keys() | steps.keys()) - named.keys())
    )


def _fold(split: frozendict[str, tuple[str, ...]], shapes: frozendict[str, tuple[str, ...]], position: int, /) -> frozendict[str, tuple[str, ...]]:
    values = {prefix: frozenset(part for key in group for part in split[key][position : position + 1]) for prefix, group in groupby(sorted(split, key=shapes.__getitem__), key=shapes.__getitem__)}
    return frozendict({key: (*shapes[key], *("*" if len(values[shapes[key]]) > 1 and _DIGIT.search(part) else part for part in parts[position : position + 1])) for key, parts in split.items()})


def _shapes(keys: Iterable[str], /) -> frozendict[str, str]:
    split = frozendict({key: tuple(_SEGMENT.findall(key)) for key in keys})
    seed: frozendict[str, tuple[str, ...]] = frozendict(dict.fromkeys(split, ()))
    folded = reduce(partial(_fold, split), range(max(map(len, split.values()), default=0)), seed)
    return frozendict({key: "".join(shape) for key, shape in folded.items()})


def _column(info: msgspec.inspect.Type, /) -> str:
    match info:
        case msgspec.inspect.IntType():
            return "BIGINT"
        case msgspec.inspect.DateTimeType():
            return "TIMESTAMPTZ"
        case msgspec.inspect.StrType() | msgspec.inspect.EnumType():
            return "VARCHAR"
        case msgspec.inspect.VarTupleType(item_type=item):
            return f"{_column(item)}[]"
        case msgspec.inspect.StructType(fields=fields):
            return f"STRUCT({', '.join(f'"{field.encode_name}" {_column(field.type)}' for field in fields)})"
        case msgspec.inspect.UnionType(types=types):
            return _column(next(kind for kind in types if not isinstance(kind, msgspec.inspect.NoneType)))
        case _:
            raise TypeError(info)


def _loaded(files: Sequence[Path], window: _Window, /) -> duckdb.DuckDBPyConnection:
    database = duckdb.connect(config={"TimeZone": "UTC"})
    record = msgspec.inspect.type_info(_Record)
    columns = {field.encode_name: _column(field.type) for field in record.fields} if isinstance(record, msgspec.inspect.StructType) else {}
    database.execute("CREATE TABLE records AS SELECT * FROM read_json($files, columns = $columns)", {"files": list(map(str, files)), "columns": columns})
    database.execute("CREATE TABLE skus (rank INTEGER, pattern VARCHAR, rate DOUBLE, public DOUBLE)")
    database.executemany("INSERT INTO skus VALUES (?, ?, ?, ?)", [(rank, sku.pattern, sku.rate, sku.public) for rank, sku in enumerate(_Sku)])
    database.execute("CREATE TABLE caches (key VARCHAR, ref VARCHAR, size BIGINT)")
    database.executemany("INSERT INTO caches VALUES (?, ?, ?)", [msgspec.structs.astuple(entry) for entry in window.caches.default_value(())])
    database.execute("""
        CREATE TABLE runs AS
        SELECT unnest(run), logs, missing, orphans, coalesce(run.head_repository.full_name, '') || ':' || coalesce(run.head_branch, '') AS line,
               regexp_extract(run.path, '([^/@]+)(@.*)?$', 1) AS workflow
        FROM records
    """)
    database.execute(
        """
        CREATE TABLE work AS
        SELECT j.*, r.workflow, r.head_sha AS sha, r.line, r.created_at AS listed,
               epoch(j.completed_at) - epoch(j.started_at) AS seconds, epoch(j.started_at) - epoch(j.created_at) AS queue,
               min(j.run_attempt) OVER (PARTITION BY j.run_id) AS opening,
               epoch(j.created_at) - epoch(min(j.created_at) OVER (PARTITION BY j.run_id, j.run_attempt)) AS start,
               j.conclusion = 'skipped' AS skipped, epoch(j.created_at) - epoch(j.started_at) > $copied AS copied,
               coalesce(list_contains($failed, j.conclusion), false) AS failed
        FROM (SELECT unnest(jobs, max_depth := 2) FROM records) j JOIN runs r ON r.id = j.run_id
        """,
        {"copied": _COPIED, "failed": sorted(_FAILED)},
    )
    database.execute("CREATE TABLE traces AS SELECT unnest(traces, max_depth := 2) FROM records")
    database.execute("CREATE TABLE events AS SELECT t.job, unnest(t.events, max_depth := 2) FROM traces t")
    database.execute("CREATE TABLE failures AS SELECT t.job, unnest(t.failures, max_depth := 2) FROM traces t")
    database.execute(
        """
        CREATE TABLE priced AS
        SELECT w.id, arg_min(CASE WHEN $public THEN s.public ELSE s.rate END, s.rank) AS rate
        FROM work w, unnest(w.labels) AS l(label) JOIN skus s ON regexp_full_match(l.label, s.pattern) GROUP BY w.id
        """,
        {"public": window.repository.visibility is _Visibility.PUBLIC},
    )
    database.execute("""
        CREATE TABLE classified AS
        WITH spread AS (SELECT f.signature FROM failures f JOIN work w ON w.id = f.job GROUP BY f.signature HAVING count(DISTINCT w.line) >= 2 AND count(DISTINCT w.sha) >= 2)
        SELECT w.*, NOT w.skipped AND NOT w.copied AND w.completed_at IS NOT NULL AS ran, p.rate, t.image, t.version,
               EXISTS (SELECT 1 FROM events e WHERE e.job = w.id AND e.outcome = 'miss') AS cold,
               w.failed AND EXISTS (SELECT 1 FROM work l WHERE l.run_id = w.run_id AND l.name = w.name AND l.run_attempt > w.run_attempt AND l.conclusion = 'success') AS retried,
               w.failed AND EXISTS (SELECT 1 FROM failures f JOIN spread USING (signature) WHERE f.job = w.id) AS spread
        FROM work w LEFT JOIN priced p USING (id) LEFT JOIN traces t ON t.job = w.id
    """)
    database.execute("""
        CREATE TABLE spans AS
        SELECT r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion,
               CASE WHEN any_value(o.opening) = 1 THEN epoch(min(o.created_at)) - epoch(r.created_at) END AS pending,
               epoch(max(o.completed_at)) - epoch(min(o.created_at)) AS wall, bool_and(o.conclusion = 'success') AS clean,
               bool_or(o.failed) AS red, max(o.completed_at) AS ended, arg_max(o.name, o.completed_at) AS last
        FROM runs r JOIN classified o ON o.run_id = r.id AND o.ran AND o.run_attempt = o.opening
        GROUP BY r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion
    """)
    keys = database.execute("SELECT key FROM caches UNION SELECT key FROM events").fetchall()
    database.execute("CREATE TABLE shapes (key VARCHAR, shape VARCHAR)")
    database.executemany("INSERT INTO shapes VALUES (?, ?)", list(_shapes(key for (key,) in keys).items()))
    return database


def _refusals(window: _Window, /) -> Iterator[str]:
    statuses = sorted((fault.status or 0 for fault in window.refused), reverse=True)
    yield from (f"  gap: {_row('runs', n=len(tuple(group)), cause='refused', status=status)}" for status, group in groupby(statuses))
    for noun, outcome in (("caches", window.caches), ("usage", window.usage), ("limit", window.limit)):
        yield from (f"  gap: {_row(noun, cause='refused', status=fault.status)}" for fault in outcome.swap().to_option().to_list())


def _gaps(database: duckdb.DuckDBPyConnection, /) -> Iterator[str]:
    for state, count in database.execute("SELECT logs, count(*) FROM runs WHERE logs <> 'read' GROUP BY logs ORDER BY 2 DESC").fetchall():
        yield f"  {_Logs(state).line}: {_row('logs', n=count, cause=_Logs(state).cause)}"
    for empty, missing, orphans, unpriced in database.execute("""
        SELECT (SELECT count(*) FROM runs r WHERE NOT EXISTS (SELECT 1 FROM work w WHERE w.run_id = r.id)), (SELECT sum(missing) FROM runs), (SELECT sum(orphans) FROM runs),
               (SELECT count(*) FROM classified WHERE ran AND rate IS NULL)
    """).fetchall():
        yield from (
            f"  gap: {_row(noun, n=count, cause=cause)}"
            for noun, count, cause in (("runs", empty, "nojobs"), ("jobs", missing, "nolog"), ("files", orphans, "nojob"), ("cost", unpriced, "unpriced"))
            if count
        )


def _workflows(database: duckdb.DuckDBPyConnection, /) -> Iterator[str]:
    rows = database.execute(
        """
        WITH decided AS (
               SELECT *, conclusion = 'success' AS green, lag(conclusion = 'success') OVER (PARTITION BY workflow, line ORDER BY created_at) AS before
               FROM spans WHERE red OR conclusion = 'success'),
             heads AS (
               SELECT h.workflow, epoch((SELECT min(g.updated_at) FROM decided g WHERE g.workflow = h.workflow AND g.line = h.line AND g.green AND (g.id = h.id OR g.created_at > h.created_at)))
                      - epoch(h.ended) AS recovery
               FROM decided h WHERE h.red AND coalesce(h.before, true)),
             recoveries AS (SELECT workflow, quantile_cont(recovery, [0.5, 0.9]) AS green, count(*) AS red, count(*) FILTER (recovery IS NULL) AS open FROM heads GROUP BY workflow)
        SELECT s.workflow, count(*), quantile_cont(s.pending, [0.5, 0.9]), count(*) FILTER (s.pending > $waited), quantile_cont(s.wall, [0.5, 0.9]) FILTER (s.clean),
               any_value(v.green), any_value(v.red), any_value(v.open)
        FROM spans s LEFT JOIN recoveries v USING (workflow) GROUP BY s.workflow ORDER BY 2 DESC, 1
        """,
        {"waited": _WAITED},
    ).fetchall()
    ends = database.execute("SELECT workflow, last, count(*) FROM spans WHERE clean GROUP BY ALL ORDER BY 1, 3 DESC, 2").fetchall()
    paths = database.execute(
        """
        WITH RECURSIVE chain AS (SELECT o.* FROM classified o JOIN spans s ON s.id = o.run_id AND s.clean WHERE o.ran AND o.run_attempt = o.opening),
             hop(run_id, id, name, created_at, depth) AS (
               SELECT run_id, arg_max(id, completed_at), arg_max(name, completed_at), arg_max(created_at, completed_at), 0 FROM chain GROUP BY run_id
               UNION ALL
               SELECT h.run_id, arg_max(c.id, c.completed_at), arg_max(c.name, c.completed_at), arg_max(c.created_at, c.completed_at), h.depth + 1
               FROM hop h JOIN chain c ON c.run_id = h.run_id AND c.created_at < h.created_at AND c.completed_at <= h.created_at + to_seconds($hop)
               GROUP BY h.run_id, h.depth),
             walked AS (SELECT run_id, string_agg(name, ' > ' ORDER BY depth DESC) AS jobs FROM hop GROUP BY run_id)
        SELECT s.workflow, w.jobs, count(*) FROM walked w JOIN spans s ON s.id = w.run_id GROUP BY ALL ORDER BY 1, 3 DESC, 2
        """,
        {"hop": _HOP},
    ).fetchall()
    lasts = {workflow: tuple(group) for workflow, group in groupby(ends, key=lambda row: row[0])}
    chains = {workflow: tuple(group) for workflow, group in groupby(paths, key=lambda row: row[0])}
    yield f"workflows: {len(rows)}"
    for workflow, count, pending, waited, wall, green, red, opened in rows:
        yield f"  {_row(_ref(workflow) or '', n=f'{count}', pending=_pair(pending), waited=waited, wall=_pair(wall), to_green=_pair(green), red=red, open=opened)}"
        yield from (f"    {_row(f'last {_ref(job)}', n=f'{runs}')}" for _, job, runs in lasts.get(workflow, ())[:_MODES])
        yield from _cut("    ", "last", len(lasts.get(workflow, ())), _MODES)
        yield from (f"    {_row('path', n=f'{runs}', jobs=_ref(jobs))}" for _, jobs, runs in chains.get(workflow, ())[:_MODES])
        yield from _cut("    ", "path", len(chains.get(workflow, ())), _MODES)


def _failures(database: duckdb.DuckDBPyConnection, /) -> Iterator[str]:
    rows = database.execute("""
        SELECT f.signature, count(*), count(DISTINCT w.run_id), count(DISTINCT w.sha), count(DISTINCT w.line), count(*) FILTER (w.retried), count(DISTINCT w.name), mode(w.name),
               min(w.run_id), max(w.run_id)
        FROM failures f JOIN classified w ON w.id = f.job WHERE f.signature <> '' GROUP BY f.signature ORDER BY 2 DESC, 1
    """).fetchall()
    yield f"failures: {len(rows)}"
    yield from _cut("  ", "failures", len(rows), _SHOWN)
    yield from (
        f"  {_row(_ref(signature) or '', n=f'{count}', runs=runs, commits=commits, branches=branches, reruns=reruns, jobs=jobs, job=_ref(job), first=first, last=last)}"
        for signature, count, runs, commits, branches, reruns, jobs, job, first, last in rows[:_SHOWN]
    )


def _jobs(database: duckdb.DuckDBPyConnection, /) -> Iterator[str]:
    rows = database.execute("""
        SELECT workflow, name, string_agg(DISTINCT array_to_string(labels, ','), ';') FILTER (ran), count(*) FILTER (ran),
               quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success'), max(seconds) FILTER (ran AND conclusion = 'success'),
               quantile_cont(queue, [0.5, 0.9]) FILTER (ran), quantile_cont(start, [0.5, 0.9]) FILTER (ran AND run_attempt = opening),
               count(*) FILTER (ran AND failed), count(*) FILTER (ran AND conclusion = 'cancelled'), count(*) FILTER (ran AND (retried OR spread)),
               count(*) FILTER (skipped AND run_attempt = opening), sum(ceil(seconds / 60)) FILTER (ran), sum(ceil(seconds / 60) * rate) FILTER (ran),
               count(*) FILTER (ran AND cold), quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND cold),
               quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND NOT cold)
        FROM classified GROUP BY workflow, name ORDER BY quantile_cont(seconds, 0.9) FILTER (ran AND conclusion = 'success') DESC NULLS LAST, 4 DESC, 2
    """).fetchall()
    steps = database.execute(
        """
        WITH s AS (SELECT workflow, name AS job, unnest(steps, max_depth := 2) FROM classified WHERE ran AND conclusion = 'success'),
             t AS (SELECT workflow, job, regexp_replace(name, '[0-9a-f]{16,}', '*', 'g') AS step, min(number) AS number,
                          quantile_cont(epoch(completed_at) - epoch(started_at), [0.5, 0.9]) AS duration
                   FROM s WHERE conclusion IS DISTINCT FROM 'skipped' AND started_at IS NOT NULL GROUP BY ALL),
             j AS (SELECT workflow, name AS job, quantile_cont(seconds, 0.9) AS p90 FROM classified WHERE ran AND conclusion = 'success' GROUP BY ALL)
        SELECT t.workflow, t.job, t.number, t.step, t.duration FROM t JOIN j USING (workflow, job) WHERE t.duration[2] >= $share * j.p90 ORDER BY 1, 2, 3
        """,
        {"share": _SHARE},
    ).fetchall()
    images = database.execute("""
        SELECT workflow, name, image, version, count(*), quantile_cont(seconds, [0.5, 0.9]) FILTER (conclusion = 'success')
        FROM classified WHERE ran AND version IS NOT NULL GROUP BY workflow, name, image, version QUALIFY count(*) OVER (PARTITION BY workflow, name) >= 2 ORDER BY 1, 2, 4
    """).fetchall()
    shown = {key: tuple(group) for key, group in groupby(steps, key=lambda row: (row[0], row[1]))}
    split = {key: tuple(group) for key, group in groupby(images, key=lambda row: (row[0], row[1]))}
    several = len({workflow for workflow, *_ in rows}) > 1
    yield f"jobs: {len(rows)}"
    yield from _cut("  ", "jobs", len(rows), _SHOWN)
    for workflow, name, runner, count, duration, longest, queue, start, failed, cancelled, flaky, skipped, minutes, cost, cold, colder, warmer in rows[:_SHOWN]:
        yield "  " + _row(
            _ref(name) or "",
            workflow=_ref(workflow) if several else None,
            runner=_ref(runner),
            n=f"{count}",
            duration=_pair(duration),
            max=_duration(longest),
            queue=_pair(queue),
            start=_pair(start),
            failed=failed,
            cancelled=cancelled,
            flaky=flaky,
            skipped=skipped,
            minutes=int(minutes or 0),
            cost=_money(cost),
        )
        yield from (f"    {_row(f'step {number}', name=_ref(step), duration=_pair(spread))}" for _, _, number, step, spread in shown.get((workflow, name), ()))
        if cold:
            yield f"    {_row('cold', n=f'{cold}', duration=_pair(colder), warm=_pair(warmer))}"
        yield from (f"    {_row(f'image {_ref(image)}', version=_ref(version), n=f'{runs}', duration=_pair(spread))}" for _, _, image, version, runs, spread in split.get((workflow, name), ()))


def _caches(window: _Window, database: duckdb.DuckDBPyConnection, /) -> Iterator[str]:
    rows = database.execute(
        """
        WITH c AS (SELECT s.shape, count(*) AS entries, sum(c.size)::BIGINT AS size, count(*) FILTER (c.ref <> $ref) AS other FROM caches c JOIN shapes s USING (key) GROUP BY s.shape),
             e AS (SELECT s.shape, count(*) FILTER (e.outcome = 'hit') AS hit, count(*) FILTER (e.outcome = 'partial') AS partial, count(*) FILTER (e.outcome = 'miss') AS miss,
                          count(*) FILTER (e.outcome = 'saved') AS saved FROM events e JOIN shapes s USING (key) GROUP BY s.shape)
        SELECT shape, c.entries, replace(format_bytes(c.size), ' ', ''), c.other, e.hit, e.partial, e.miss, e.saved, c.shape IS NOT NULL
        FROM c FULL JOIN e USING (shape) ORDER BY c.size DESC NULLS LAST, coalesce(e.miss, 0) + coalesce(e.partial, 0) DESC, 1
        """,
        {"ref": f"refs/heads/{window.repository.default_branch}"},
    ).fetchall()
    usage = window.usage.to_option()
    size = usage.map(lambda value: database.execute("SELECT replace(format_bytes($size), ' ', '')", {"size": value.active_caches_size_in_bytes}).fetchall()[0][0])
    yield "caches: " + _row(
        f"{sum(live for *_, live in rows)}",
        entries=usage.map(lambda value: value.active_caches_count).to_optional(),
        size=size.to_optional(),
        limit=window.limit.to_option().map(lambda value: f"{value.max_cache_size_gb}GB").to_optional(),
    )
    yield from _cut("  ", "caches", len(rows), _SHOWN)
    yield from (
        f"  {_row(_ref(shape) or '', entries=entries, size=size, other=other, hit=hit, partial=partial, miss=miss, saved=saved)}"
        for shape, entries, size, other, hit, partial, miss, saved, _ in rows[:_SHOWN]
    )


def _head(window: _Window, /) -> Iterator[str]:
    scope, plus = window.scope, "+" if window.total >= _CAP else ""
    filters = tuple(f"{name}={_ref(value)}" for name, value in (("workflow", scope.workflow), *scope.filters) if value is not None)
    yield f"runs {window.repository.full_name}"
    if filters:
        yield f"  scope: {' '.join(filters)}"
    yield f"  runs: {window.listed} of {window.total}{plus}" if window.listed < window.total else f"  runs: {window.listed}"
    if window.listed < window.total:
        yield f"  cut: {_row('runs', n=f'{window.total - window.listed}{plus}', cause='--runs')}"


def _history(window: _Window, database: duckdb.DuckDBPyConnection, /) -> Iterator[str]:
    ((oldest, newest, green, decided, minutes, billed, cost),) = database.execute(
        """
        SELECT strftime(min(created_at), '%Y-%m-%dT%H:%MZ'), strftime(max(created_at), '%Y-%m-%dT%H:%MZ'), count(*) FILTER (run_attempt = 1 AND conclusion = 'success'),
               count(*) FILTER (conclusion = 'success' OR list_contains($failed, conclusion)),
               (SELECT sum(ceil(seconds / 60)) FROM classified WHERE ran), (SELECT sum(ceil(seconds / 60)) FILTER (rate > 0) FROM classified WHERE ran),
               (SELECT sum(ceil(seconds / 60) * rate) FROM classified WHERE ran)
        FROM runs
        """,
        {"failed": sorted(_FAILED)},
    ).fetchall()
    conclusions = database.execute("SELECT coalesce(conclusion, 'none'), count(*) FROM runs GROUP BY 1 ORDER BY 2 DESC, 1").fetchall()
    yield from _head(window)
    yield f"  window: {oldest}..{newest}"
    yield f"  conclusions: {_counts(conclusions)}"
    if decided:
        yield f"  first attempt: {green} of {decided}"
    yield f"  cost: {_row(_money(cost or 0.0) or '', minutes=int(minutes or 0), billed=int(billed or 0))}"
    yield from _refusals(window)
    yield from _gaps(database)
    yield from _workflows(database)
    yield from _failures(database)
    yield from _jobs(database)
    yield from _caches(window, database)


def _diagnosis(run: _Run, jobs: tuple[_Job, ...], logs: Result[_Archive, _Fault], notes: frozendict[int, Result[tuple[_Annotation, ...], _Fault]], /) -> Iterator[str]:
    ran = tuple(job for job in jobs if job.conclusion is not _Conclusion.SKIPPED)
    first = min((job.created_at for job in ran), default=run.run_started_at)
    last = max((job.completed_at or job.started_at for job in ran), default=first)
    archive = logs.default_value(_Archive(traces=frozendict(), missing=0, orphans=0))
    traces = {job.id: archive.traces.get(job.id, _Trace(job=job.id)) for job in jobs}
    failed = tuple(job for job in jobs if job.conclusion in _FAILED)
    keyed = tuple((job, failure, tuple(_VARYING.sub("#", line) for line in failure.lines)) for job in failed for failure in traces[job.id].failures)
    owners = {block: job for job, _, block in reversed(keyed)}
    shards = Counter(block for _, _, block in keyed)
    blocks = {(job.id, failure.step): block for job, failure, block in keyed}
    names = {(job.id, step.number): step.name for job in jobs for step in job.steps}
    yield f"run {run.id} {_ref(run.name)} {run.conclusion or 'none'}"
    yield f"  url: {run.html_url}"
    yield f"  commit: {_row(run.head_sha[:9], title=_ref(run.display_title))}"
    yield f"  event: {_row(run.event, branch=_ref(run.head_branch))}"
    if run.run_attempt > 1:
        yield f"  attempt: {run.run_attempt}"
    yield f"  pending: {_duration(first.timestamp() - run.run_started_at.timestamp())}"
    yield f"  wall: {_duration(last.timestamp() - first.timestamp())}"
    yield from (f"  gap: {_row('logs', cause='expired' if fault.status in _EXPIRED else 'refused', status=fault.status)}" for fault in logs.swap().to_option().to_list())
    yield from (f"  gap: {_row(noun, n=count, cause=cause)}" for noun, count, cause in (("jobs", archive.missing, "nolog"), ("files", archive.orphans, "nojob")) if count)
    yield f"jobs: {_row(f'{len(jobs)}', **{name: len(tuple(group)) for name, group in groupby(sorted(f'{job.conclusion or "none"}' for job in jobs))})}"
    yield f"failed: {_row(f'{len(failed)}', steps=sum(step.conclusion in _FAILED for job in failed for step in job.steps))}"
    for job in failed:
        trace, held = traces[job.id], notes.get(job.id, Ok(()))
        timing = {"queue": _duration(job.started_at.timestamp() - job.created_at.timestamp()), "duration": _duration(job.seconds)}
        yield f"  {_row(_ref(job.name) or '', result=job.conclusion, runner=_ref(','.join(job.labels)), image=_ref(trace.image), version=_ref(trace.version), **timing)}"
        yield from (f"    gap: {_row('annotations', cause='refused', status=fault.status)}" for fault in held.swap().to_option().to_list())
        yield from (
            f"    {_row(f'annotation {_ref(f"{note.path}:{note.start_line}")}', level=note.annotation_level, message=_ref(next(iter(note.message.splitlines()), '')))}"
            for note in held.default_value(())
        )
        captured = {failure.step: failure for failure in trace.failures}
        for step in (step for step in job.steps if step.conclusion in _FAILED):
            block = option.of_optional(blocks.get((job.id, step.number)))
            owner = block.map(owners.__getitem__).filter(lambda found: found.id != job.id)
            count = block.map(shards.__getitem__).filter(lambda total: total > 1).to_optional()
            signature = option.of_optional(captured.get(step.number)).map(lambda found: found.signature).filter(bool).map(_ref).to_optional()
            yield f"    {_row(f'step {step.number}', name=_ref(step.name), result=step.conclusion, signature=signature, jobs=count, same=owner.map(lambda found: _ref(found.name)).to_optional())}"
            if owner.is_none() and (failure := captured.get(step.number)) is not None:
                yield from _cut("      ", "lines", failure.length, _LOGGED)
                yield from (f"      log: {line}" for line in failure.lines if line.strip())
    events = tuple((job, event) for job in jobs for event in traces[job.id].events)
    yield f"caches: {len(events)}"
    yield from (f"  {_row(_ref(job.name) or '', step=event.step, name=_ref(names.get((job.id, event.step))), outcome=event.outcome, key=event.key)}" for job, event in events)


def _parsed(_: object, tokens: Sequence[Token], /) -> _History | _Single:
    text = tokens[0].value
    match text:
        case str() if text.isdigit():
            return _Single(repo=NOTHING, run=int(text), attempt=NOTHING)
        case str() if hit := _URL.fullmatch(text):
            return _Single(repo=Some(hit["repo"]), run=int(hit["run"]), attempt=option.of_optional(hit["attempt"]).map(int))
        case str() if _REPO.fullmatch(text):
            return _History(repo=Some(text))
        case _:
            raise ValueError(f"target={_ref(text)} accepts=owner/repo,run-id,run-url")


async def _gh(limiter: anyio.CapacityLimiter, arguments: tuple[str, ...], /, *, retries: int = _RETRIES) -> Result[bytes, _Fault]:
    try:
        async with limiter:
            done = await anyio.run_process(("gh", "api", *arguments), check=False)
    except OSError as error:
        return Error(_Fault(call=" ".join(arguments), reason=f"{error}", code=os.EX_UNAVAILABLE))
    stderr = done.stderr.decode("utf-8", "replace")
    status = option.of_optional(_STATUS.search(stderr)).map(lambda hit: int(hit["status"])).to_optional()
    reason = next(iter(stderr.strip().splitlines()[-1:]), "")
    if done.returncode and retries and (status or 0) >= HTTPStatus.INTERNAL_SERVER_ERROR:
        await anyio.sleep(_RETRIES - retries + 1)
        return await _gh(limiter, arguments, retries=retries - 1)
    return Ok(done.stdout) if done.returncode == 0 else Error(_Fault(call=" ".join(arguments), reason=reason, code=done.returncode, status=status))


async def _api[T](limiter: anyio.CapacityLimiter, decode: Callable[[bytes], T], arguments: tuple[str, ...], /) -> Result[T, _Fault]:
    return (await _gh(limiter, arguments)).bind(lambda raw: _decoded(decode, arguments, raw))


async def _attempts(limiter: anyio.CapacityLimiter, repo: str, run: int, attempts: Iterable[int], /) -> Result[tuple[_Job, ...], _Fault]:
    decode = msgspec.json.Decoder(_Job).decode_lines
    pages = await anyio.amap(
        lambda attempt: _api(limiter, decode, ("-X", "GET", "--paginate", "--jq", ".jobs[]", f"repos/{repo}/actions/runs/{run}/attempts/{attempt}/jobs", "-F", f"per_page={_PAGE}")), attempts
    )
    seed: Result[tuple[_Job, ...], _Fault] = Ok(())
    return reduce(lambda held, page: held.bind(lambda jobs: page.map(lambda more: (*jobs, *more))), pages, seed)


async def _stored(path: anyio.Path, /) -> Option[_Record]:
    try:
        raw = await path.read_bytes()
    except FileNotFoundError:
        return NOTHING
    return catch(msgspec.json.Decoder(_Record).decode, exception=msgspec.DecodeError)(raw).to_option()


async def _record(limiter: anyio.CapacityLimiter, repo: str, entry: tuple[_Run, bool], /) -> Result[Path, _Fault]:
    run, wanted = entry
    path = anyio.Path(_STORE / repo / f"{run.id}.json")
    kept = (await _stored(path)).filter(lambda record: record.run.run_attempt == run.run_attempt)
    if kept.filter(lambda record: record.logs.settled or not wanted).is_some():
        return Ok(Path(path))
    match kept:
        case Some(record):
            listed: Result[tuple[_Job, ...], _Fault] = Ok(record.jobs)
        case Nothing():
            listed = await _attempts(limiter, repo, run.id, range(1, run.run_attempt + 1))
    match listed:
        case Ok(jobs) if wanted and jobs:
            opening = min(job.run_attempt for job in jobs)
            logs = await _gh(limiter, (f"repos/{repo}/actions/runs/{run.id}/attempts/{opening}/logs",))
            chosen = tuple(job for job in jobs if job.run_attempt == opening)
            archive = logs.map(lambda raw: _archive(raw, chosen))
            state = archive.map(lambda _: _Logs.READ).default_with(lambda fault: _Logs.EXPIRED if fault.status in _EXPIRED else _Logs.REFUSED)
            held = archive.default_value(_Archive(traces=frozendict(), missing=0, orphans=0))
            traces = tuple(msgspec.structs.replace(trace, failures=tuple(msgspec.structs.replace(failure, lines=(), length=0) for failure in trace.failures)) for trace in held.traces.values())
            record = _Record(run=run, jobs=jobs, logs=state, traces=traces, missing=held.missing, orphans=held.orphans)
        case Ok(jobs):
            record = _Record(run=run, jobs=jobs, logs=_Logs.UNREAD if jobs else _Logs.READ)
        case Error() as refused:
            return refused
    await path.parent.mkdir(parents=True, exist_ok=True)
    await path.write_bytes(msgspec.json.encode(record))
    return Ok(Path(path))


async def _listed(limiter: anyio.CapacityLimiter, repo: str, scope: _Scope, /) -> Result[tuple[tuple[_Run, ...], int], _Fault]:
    path = f"repos/{repo}/actions/workflows/{quote(scope.workflow, safe='')}/runs" if scope.workflow is not None else f"repos/{repo}/actions/runs"
    fields = ("-X", "GET", path, "-f", "status=completed", "-F", f"per_page={_PAGE}", *(part for name, value in scope.filters for part in ("-f", f"{name}={value}")))
    decode = msgspec.json.Decoder(_Page).decode
    match await _api(limiter, decode, (*fields, "-F", "page=1")):
        case Ok(first):
            later = range(2, math.ceil(min(scope.runs, first.total_count, _CAP) / _PAGE) + 1)
            pages = await anyio.amap(lambda page: _api(limiter, decode, (*fields, "-F", f"page={page}")), later)
            seed: Result[tuple[_Run, ...], _Fault] = Ok(first.workflow_runs)
            runs = reduce(lambda held, page: held.bind(lambda runs: page.map(lambda more: (*runs, *more.workflow_runs))), pages, seed)
            return runs.map(lambda runs: (runs[: scope.runs], first.total_count))
        case Error() as refused:
            return refused


async def _pruned(folder: anyio.Path, /) -> None:
    held = sorted([int(path.stem) async for path in folder.glob("*.json") if path.stem.isdigit()], reverse=True)
    await anyio.amap(lambda run: (folder / f"{run}.json").unlink(missing_ok=True), held[_CAP:])


# --- [COMPOSITION] ----------------------------------------------------------------------


async def _analyze(limiter: anyio.CapacityLimiter, target: _History, scope: _Scope, /) -> Result[tuple[str, ...], _Fault]:
    match await _api(limiter, msgspec.json.Decoder(_Repository).decode, (f"repos/{target.repo.default_value(_CURRENT)}",)):
        case Ok(repository):
            repo = repository.full_name
        case Error() as refused:
            return refused
    listed, caches, usage, limit = await anyio.gather(
        _listed(limiter, repo, scope),
        _api(
            limiter,
            lambda raw: tuple(msgspec.json.Decoder(_Cache).decode_lines(raw)),
            ("-X", "GET", "--paginate", "--jq", ".actions_caches[]", f"repos/{repo}/actions/caches", "-F", f"per_page={_PAGE}"),
        ),
        _api(limiter, msgspec.json.Decoder(_Usage).decode, (f"repos/{repo}/actions/cache/usage",)),
        _api(limiter, msgspec.json.Decoder(_Limit).decode, (f"repos/{repo}/actions/cache/storage-limit",)),
    )
    match listed:
        case Ok((runs, total)):
            pass
        case Error() as refused:
            return refused
    stored = await anyio.amap(partial(_record, limiter, repo), ((run, index < scope.logs) for index, run in enumerate(runs)))
    await _pruned(anyio.Path(_STORE / repo))
    files = tuple(path for outcome in stored for path in outcome.to_option().to_list())
    refused = tuple(fault for outcome in stored for fault in outcome.swap().to_option().to_list())
    window = _Window(repository=repository, scope=scope, total=total, listed=len(runs), refused=refused, caches=caches, usage=usage, limit=limit)
    return Ok(tuple(_history(window, _loaded(files, window)) if files else (*_head(window), *_refusals(window))))


async def _diagnose(limiter: anyio.CapacityLimiter, target: _Single, /) -> Result[tuple[str, ...], _Fault]:
    base = f"repos/{target.repo.default_value(_CURRENT)}/actions/runs/{target.run}"
    match await _api(limiter, msgspec.json.Decoder(_Run).decode, (target.attempt.map(lambda attempt: f"{base}/attempts/{attempt}").default_value(base),)):
        case Ok(run):
            repo = run.repository.full_name
        case Error() as refused:
            return refused
    listed, logs = await anyio.gather(_attempts(limiter, repo, run.id, (run.run_attempt,)), _gh(limiter, (f"repos/{repo}/actions/runs/{run.id}/attempts/{run.run_attempt}/logs",)))
    match listed:
        case Ok(jobs):
            failed = tuple(job for job in jobs if job.conclusion in _FAILED)
        case Error() as refused:
            return refused
    notes = await anyio.amap(lambda job: _api(limiter, msgspec.json.Decoder(tuple[_Annotation, ...]).decode, (f"repos/{repo}/check-runs/{job.id}/annotations",)), failed)
    return Ok(tuple(_diagnosis(run, jobs, logs.map(lambda raw: _archive(raw, jobs)), frozendict(zip((job.id for job in failed), notes, strict=True)))))


_HERE = _History()
app = App(help=__doc__, result_action="sys_exit", default_parameter=Parameter(negative=()))


@app.default
async def runs(
    target: Annotated[_History | _Single, Parameter(converter=_parsed, n_tokens=1, accepts_keys=False, show_default=False)] = _HERE,
    /,
    *,
    workflow: str | None = None,
    count: Annotated[int, Parameter(name="--runs", validator=validators.Number(gte=1, lte=_CAP))] = 100,
    logs: Annotated[int, Parameter(validator=validators.Number(gte=0, lte=_CAP))] = 50,
    branch: str | None = None,
    event: str | None = None,
) -> int:
    """Report run history of a repository, or the failures of one run.

    Args:
        target: Repository as owner/name, run id, or run URL (an attempt URL selects that attempt), the gh repository of the working folder when absent.
        workflow: Workflow file name or id the history reads, every workflow when absent.
        count: Newest completed runs the history reads jobs and steps of, GitHub listing at most 1000.
        logs: Newest runs among them the history reads log archives of, for cache outcomes, failure signatures, and image versions.
        branch: Branch the history reads, every branch when absent.
        event: Triggering event the history reads, every event when absent.

    Returns:
        Exit status, the status of a refused gh call.
    """
    limiter = anyio.CapacityLimiter(_CALLS)
    match target:
        case _History():
            outcome = await _analyze(limiter, target, _Scope(workflow=workflow, runs=count, logs=min(logs, count), branch=branch, event=event))
        case _Single():
            outcome = await _diagnose(limiter, target)
    match outcome:
        case Ok(lines):
            sys.stdout.writelines(f"{line}\n" for line in lines)
            return 0
        case Error(fault):
            sys.stdout.write(f"{target.subject}\n  failed: {_row(_ref(fault.call) or '', status=fault.status, reason=_ref(fault.reason))}\n")
            return fault.code


if __name__ == "__main__":
    app()
