#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "duckdb", "expression", "httpx2", "msgspec"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports GitHub Actions run history or one run's failures."""

from contextlib import asynccontextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta, UTC
from enum import auto, StrEnum
import os
import re
import sys
from typing import Annotated
lazy from collections import Counter
lazy from collections.abc import AsyncGenerator, Awaitable, Callable, Iterable, Iterator, Mapping, Sequence
lazy from functools import partial, reduce
lazy from heapq import nsmallest
lazy from http import HTTPStatus
lazy import io
lazy from itertools import accumulate, chain, dropwhile, groupby, islice, repeat, starmap, takewhile
lazy from pathlib import Path
lazy import shlex
lazy import subprocess
lazy import tempfile
lazy from typing import TypeForm
lazy from urllib.parse import quote, urlparse
lazy import zipfile

from cyclopts import App, Parameter, validators
import msgspec
lazy import anyio
lazy import duckdb
lazy from expression import Error, fst, Ok, Result, Some
lazy from expression.collections import seq
lazy from expression.extra.result import catch
lazy import httpx2

# --- [CONSTANTS] ------------------------------------------------------------------------

_FAILED = frozenset({"failure", "timed_out", "startup_failure"})
_SHOWN = 20
_LISTED = 1000
_INSTANT = "%Y-%m-%dT%H:%M:%S.%f"
_RAW_MAP = msgspec.json.Decoder(dict[str, msgspec.Raw])
_VARYING = re.compile(r"[0-9a-f]*\d[0-9a-f]*(?:\.\d+)*")
_EVENT = re.compile(r"(?:(?P<partial>Cache hit for restore-key)|(?P<hit>Cache hit for)|(?P<miss>Cache not found for input keys)|(?P<saved>Cache saved with key)): ")
_ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_STAMP = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?Z ?", re.MULTILINE)
_QUOTED = re.compile(r'[\s="]')
_EXITED = re.compile(r"Process completed with exit code \d+\.")
_FAILING = re.compile(r"\s*(?:FAIL(?:ED)?\b|ERROR\b|[Ee]rror(?:\[\w+\])?:|thread '.*' panicked)")
_OPENED = re.compile(r"([(\[]) ")
_KEY_END = re.compile(r"[,\s]")
_KEY_PART = re.compile(r"[^-_.:/@]+|[-_.:/@]+")
_WHOLE_LOG = re.compile(r"(-?)\d+_(.*)\.txt")
_STEP_LOG = re.compile(r"(\d+)_.*\.txt")
_RUN_URL = re.compile(r"(?:https://(?P<host>[\w.-]+)/(?P<repo>[\w.-]+/[\w.-]+)/actions/runs/)?(?P<run>\d+)(?:/attempts/(?P<attempt>\d+))?(?:/job/\d+)?/?")
_REPO = re.compile(r"(?:(?P<host>[\w.-]+)/)?(?P<repo>[\w.-]+/[\w.-]+)/?")
_TABLES = frozendict({
    "runs": """FROM records SELECT unnest(run), unread: archives IS NULL AND len(jobs) > 0, line: concat(run.head_repository.full_name, ':', run.head_branch),
        workflow: regexp_extract(run.path, '([^/@]+)(@.*)?$', 1)""",
    "archives": "FROM records SELECT run_id: run.id, unnest(archives, max_depth := 2)",
    "traces": "FROM archives SELECT unnest(traces, max_depth := 2)",
    "events": "FROM traces SELECT job, unnest(events, max_depth := 2)",
    "failures": "FROM traces SELECT job, unnest(failures, max_depth := 2)",
    "work": """FROM (FROM records SELECT unnest(jobs, max_depth := 2)) j JOIN runs r ON r.id = j.run_id
        SELECT j.*, r.workflow, sha: r.head_sha, r.line, seconds: epoch(j.completed_at - j.started_at), queue: epoch(j.started_at - j.created_at),
          opening: min(j.run_attempt) OVER (PARTITION BY j.run_id), same_name: count() OVER (PARTITION BY j.run_id, j.run_attempt, j.name),
          start: epoch(j.created_at - min(j.created_at) OVER (PARTITION BY j.run_id, j.run_attempt)), skipped: j.conclusion = 'skipped',
          ran: NOT skipped AND queue >= -5 AND j.completed_at IS NOT NULL, failed: coalesce(list_contains(getvariable('failed'), j.conclusion), false)""",
    "jobs": """WITH spread AS (FROM failures f JOIN work w ON w.id = f.job SELECT f.signature GROUP BY ALL HAVING count(DISTINCT w.line) >= 2 AND count(DISTINCT w.sha) >= 2),
        labeled AS (FROM work w, unnest(w.labels) AS l(label) SELECT w.id, price: CASE
          WHEN label = 'self-hosted' THEN {rank: 0, rate: 0.0, public: 0.0}
          WHEN label = 'ubuntu-slim' THEN {rank: 1, rate: 0.002, public: 0.0}
          WHEN regexp_full_match(label, 'ubuntu-.+-arm') THEN {rank: 2, rate: 0.005, public: 0.0}
          WHEN regexp_full_match(label, 'ubuntu-.+') THEN {rank: 3, rate: 0.006, public: 0.0}
          WHEN regexp_full_match(label, 'windows-.+') THEN {rank: 4, rate: 0.010, public: 0.0}
          WHEN regexp_full_match(label, 'macos-.+-xlarge') THEN {rank: 5, rate: 0.102, public: 0.102}
          WHEN regexp_full_match(label, 'macos-.+-large') THEN {rank: 6, rate: 0.077, public: 0.077}
          WHEN regexp_full_match(label, 'macos-.+') THEN {rank: 7, rate: 0.062, public: 0.0}
        END),
        priced AS (FROM labeled SELECT id, rate: arg_min(if(getvariable('private'), price.rate, price.public), price.rank) GROUP BY ALL)
        FROM work w LEFT JOIN priced p USING (id) LEFT JOIN traces t ON t.job = w.id
        SELECT w.*, minutes: ceil(w.seconds / 60), cost: minutes * p.rate::DOUBLE, t.image, t.version,
          cold: CASE WHEN t.job IS NOT NULL THEN EXISTS (FROM events e WHERE e.job = w.id AND e.outcome = 'miss') END,
          retried: w.failed AND w.same_name = 1 AND EXISTS (FROM work l WHERE l.run_id = w.run_id AND l.name = w.name AND l.same_name = 1 AND l.run_attempt > w.run_attempt AND l.conclusion = 'success'),
          spread: w.failed AND EXISTS (FROM failures f JOIN spread USING (signature) WHERE f.job = w.id)""",
    "spans": """FROM runs r JOIN jobs j ON j.run_id = r.id AND j.ran AND j.run_attempt = j.opening
        SELECT r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion, pending: epoch(min(j.created_at - r.created_at) FILTER (j.opening = 1)),
          wall: epoch(max(j.completed_at) - min(j.created_at)), clean: bool_and(j.conclusion = 'success'), red: bool_or(j.failed), ended: max(j.completed_at), last: arg_max(j.name, j.completed_at)
        GROUP BY ALL""",
})
_SECTIONS = frozendict({
    "window": """WITH spend AS (FROM jobs SELECT cost: sum(cost) FILTER (ran), minutes: (sum(minutes) FILTER (ran))::BIGINT, billed: (sum(minutes) FILTER (ran AND cost > 0))::BIGINT,
          unpriced: count() FILTER (ran AND cost IS NULL)),
        held AS (FROM archives SELECT missing: sum(missing), orphans: sum(orphans)),
        tally AS (FROM runs SELECT conclusion, n: count() GROUP BY ALL),
        gaps AS (FROM (FROM archives SELECT run_id, logs UNION ALL FROM runs SELECT id, 'unread' WHERE unread)
            SELECT gap: 'logs', n: count(DISTINCT run_id), cause: if(logs = 'unread', '--logs', logs) WHERE logs <> 'read' GROUP BY ALL
          UNION ALL
          FROM (VALUES ('runs', (FROM runs ANTI JOIN work w ON w.run_id = runs.id SELECT count()), 'nojobs'), ('jobs', (FROM held SELECT missing), 'nolog'),
            ('files', (FROM held SELECT orphans), 'nojob'), ('cost', (FROM spend SELECT unpriced), 'unpriced')) v(gap, n, cause) SELECT * WHERE n > 0),
        span AS (FROM runs SELECT "window": strftime(min(created_at), '%Y-%m-%dT%H:%MZ') || '..' || strftime(max(created_at), '%Y-%m-%dT%H:%MZ'),
          first_attempt: count() FILTER (run_attempt = 1 AND conclusion = 'success') || '/' || count() FILTER (conclusion = 'success' OR list_contains(getvariable('failed'), conclusion)))
        FROM span, spend s SELECT span.*, s.cost, s.minutes, s.billed, conclusion: (FROM tally t SELECT list(t ORDER BY n DESC)), gap: (FROM gaps g SELECT list(g))""",
    "workflows": """WITH RECURSIVE decided AS (FROM spans SELECT *, green: conclusion = 'success', before: lag(conclusion = 'success') OVER (PARTITION BY workflow, line ORDER BY created_at) WHERE red OR conclusion = 'success'),
        heads AS (FROM decided h SELECT h.workflow, recovery: epoch((FROM decided g SELECT min(g.updated_at) WHERE g.workflow = h.workflow AND g.line = h.line AND g.green AND (g.id = h.id OR g.created_at > h.created_at)) - h.ended)
          WHERE h.red AND coalesce(h.before, true)),
        recoveries AS (FROM heads SELECT workflow, to_green: quantile_cont(recovery, [0.5, 0.9]), red: count(), open: count() FILTER (recovery IS NULL) GROUP BY ALL),
        lasts AS (FROM (FROM spans SELECT workflow, last, n: count() WHERE clean GROUP BY ALL) SELECT workflow, last: list({job: last, n: n} ORDER BY n DESC, last) GROUP BY ALL),
        links AS (FROM jobs j JOIN spans s ON s.id = j.run_id AND s.clean SELECT j.run_id, j.id, j.name, j.created_at, j.completed_at WHERE j.ran AND j.run_attempt = j.opening),
        hop(run_id, id, name, created_at, depth) AS (FROM links SELECT run_id, arg_max(id, completed_at), arg_max(name, completed_at), arg_max(created_at, completed_at), 0 GROUP BY run_id UNION ALL
          FROM hop h JOIN links l ON l.run_id = h.run_id AND l.created_at < h.created_at AND l.completed_at <= h.created_at + INTERVAL 3 SECONDS
          SELECT h.run_id, arg_max(l.id, l.completed_at), arg_max(l.name, l.completed_at), arg_max(l.created_at, l.completed_at), h.depth + 1 GROUP BY h.run_id, h.depth),
        walked AS (FROM hop SELECT run_id, jobs: string_agg(name, ' > ' ORDER BY depth DESC) GROUP BY ALL),
        paths AS (FROM (FROM walked w JOIN spans s ON s.id = w.run_id SELECT s.workflow, w.jobs, n: count() GROUP BY ALL) SELECT workflow, path: list({jobs: jobs, n: n} ORDER BY n DESC, jobs) GROUP BY ALL)
        FROM spans LEFT JOIN (FROM recoveries SELECT * RENAME (red AS red_)) USING (workflow) LEFT JOIN (FROM lasts SELECT * RENAME (last AS last_)) USING (workflow) LEFT JOIN paths USING (workflow)
        SELECT workflow, n: count(), pending: quantile_cont(pending, [0.5, 0.9]), waited: count() FILTER (pending > 60), wall: quantile_cont(wall, [0.5, 0.9]) FILTER (clean),
          to_green: any_value(to_green), red: any_value(red_), open: any_value(open), last: any_value(last_), path: any_value(path) GROUP BY ALL ORDER BY n DESC, 1""",
    "failures": """FROM failures f JOIN jobs j ON j.id = f.job
        SELECT f.signature, n: count(), runs: count(DISTINCT j.run_id), commits: count(DISTINCT j.sha), branches: count(DISTINCT j.line), reruns: count() FILTER (j.retried),
          jobs: count(DISTINCT j.name), job: mode(j.name), first: min(j.run_id), last: max(j.run_id) WHERE f.signature <> '' GROUP BY ALL ORDER BY n DESC, 1""",
    "jobs": """WITH timed AS (FROM (FROM (FROM jobs SELECT workflow, job: name, unnest(steps, max_depth := 2) WHERE ran AND conclusion = 'success')
            SELECT workflow, name: job, number, step: regexp_replace(name, '[0-9a-f]{16,}', '*', 'g'), seconds: epoch(completed_at - started_at) WHERE conclusion IS DISTINCT FROM 'skipped' AND started_at IS NOT NULL)
          SELECT workflow, name, number: min(number), step, duration: quantile_cont(seconds, [0.5, 0.9]) GROUP BY ALL),
        tails AS (FROM jobs SELECT workflow, name, p90: quantile_cont(seconds, 0.9) WHERE ran AND conclusion = 'success' GROUP BY ALL),
        steps AS (FROM timed JOIN tails USING (workflow, name) SELECT workflow, name, step: list({number: number, name: step, duration: duration} ORDER BY number) WHERE duration[2] >= 0.1 * p90 GROUP BY ALL),
        versions AS (FROM jobs SELECT workflow, name, image, version, n: count(), duration: quantile_cont(seconds, [0.5, 0.9]) FILTER (conclusion = 'success') WHERE ran AND version IS NOT NULL
          GROUP BY workflow, name, image, version QUALIFY count() OVER (PARTITION BY workflow, name) >= 2),
        images AS (FROM versions SELECT workflow, name, image: list({image: image, version: version, n: n, duration: duration} ORDER BY version) GROUP BY ALL)
        FROM jobs LEFT JOIN steps USING (workflow, name) LEFT JOIN images i USING (workflow, name)
        SELECT name, workflow: CASE WHEN count() OVER () > count() OVER (PARTITION BY workflow) THEN workflow END, runner: string_agg(DISTINCT array_to_string(labels, ','), ';') FILTER (ran),
          n: count() FILTER (ran), duration: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success'), max: to_seconds(max(seconds) FILTER (ran AND conclusion = 'success')),
          queue: quantile_cont(queue, [0.5, 0.9]) FILTER (ran), start: quantile_cont(start, [0.5, 0.9]) FILTER (ran AND run_attempt = opening), failed: count() FILTER (ran AND failed),
          cancelled: count() FILTER (ran AND conclusion = 'cancelled'), flaky: count() FILTER (ran AND (retried OR spread)), skipped: count() FILTER (skipped AND run_attempt = opening),
          minutes: (sum(minutes) FILTER (ran))::BIGINT, cost: sum(cost) FILTER (ran), step: any_value(step), cold: list_filter([{n: count() FILTER (ran AND cold),
          duration: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND cold), warm: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND NOT cold)}], lambda row: row.n > 0),
          image: any_value(i.image) GROUP BY workflow, name ORDER BY duration[2] DESC NULLS LAST, n DESC, 1""",
    "caches": """WITH stored AS (FROM caches JOIN shapes USING (key) SELECT shape, entries: count(), size: sum(size_in_bytes), other: count() FILTER (ref <> getvariable('ref')) GROUP BY ALL),
        read AS (FROM events JOIN shapes USING (key) SELECT shape, hit: count() FILTER (outcome = 'hit'), partial: count() FILTER (outcome = 'partial'), miss: count() FILTER (outcome = 'miss'),
          saved: count() FILTER (outcome = 'saved') GROUP BY ALL)
        FROM stored FULL JOIN read USING (shape) SELECT shape, entries, size: replace(format_bytes(size::BIGINT), ' ', ''), other, hit, partial, miss, saved
        ORDER BY stored.size DESC NULLS LAST, coalesce(miss, 0) + coalesce(partial, 0) DESC, 1""",
})

# --- [MODELS] ---------------------------------------------------------------------------


class _Archive(StrEnum):
    READ = auto()
    EXPIRED = auto()
    REFUSED = auto()
    UNREAD = auto()

    @property
    def settled(self) -> bool:
        return self in {_Archive.READ, _Archive.EXPIRED}


class _Step(msgspec.Struct, frozen=True, gc=False):
    name: str
    number: int
    conclusion: str | None = None
    started_at: datetime | None = None
    completed_at: datetime | None = None


class _Job(msgspec.Struct, frozen=True, gc=False):
    id: int
    run_id: int
    name: str
    created_at: datetime
    started_at: datetime
    run_attempt: int | None = None
    conclusion: str | None = None
    completed_at: datetime | None = None
    labels: tuple[str, ...] = ()
    steps: tuple[_Step, ...] = ()
    check_run_url: str | None = None


class _Owner(msgspec.Struct, frozen=True, gc=False):
    full_name: str

    @property
    def api(self) -> str:
        return f"repos/{self.full_name}"


class _View(msgspec.Struct, frozen=True, gc=False, rename="camel"):
    name_with_owner: str
    url: str = ""


class _Cache(msgspec.Struct, frozen=True, gc=False):
    key: str
    ref: str
    size_in_bytes: int


class _Annotation(msgspec.Struct, frozen=True, gc=False):
    path: str
    start_line: int
    annotation_level: str
    message: str


class _Message(msgspec.Struct, frozen=True, gc=False):
    message: str = ""


class _Usage(msgspec.Struct, frozen=True, gc=False):
    active_caches_size_in_bytes: int


class _Limit(msgspec.Struct, frozen=True, gc=False):
    max_cache_size_gb: int


class _Event(msgspec.Struct, frozen=True, gc=False):
    step: int
    outcome: str
    key: str


class _Bound(msgspec.Struct, frozen=True, gc=False):
    number: int
    name: str
    start: str
    end: str

    def holds(self, stamp: str | None, /) -> bool:
        return stamp is None or self.start <= stamp < self.end


class _Failure(msgspec.Struct, frozen=True, gc=False):
    step: int
    signature: str
    lines: tuple[str, ...] = ()
    length: int = 0

    @classmethod
    def read(cls, step: int, lines: Sequence[str], /) -> _Failure:
        opening = lines.index("##[endgroup]") + 1 if next(iter(lines), "").startswith("##[group]Run ") and "##[endgroup]" in lines else 0
        head = lines[opening : max((i for i, line in enumerate(lines) if line.startswith("##[error]")), default=len(lines) - 1) + 1]
        errors = tuple(line.removeprefix("##[error]") for line in head if line.startswith("##[error]"))
        candidates = chain(
            (line for line in errors if not _EXITED.fullmatch(line)),
            (line for line in head if _FAILING.match(line)),
            errors,
            (line for line in reversed(head) if line.strip() and not line.startswith("##[")),
        )
        return cls(step, _OPENED.sub(r"\1", " ".join(_VARYING.sub("#", next(candidates, "")).split()))[:120], tuple(head[-60:]), len(head))


class _Trace(msgspec.Struct, frozen=True, gc=False):
    job: int
    events: tuple[_Event, ...] = ()
    failures: tuple[_Failure, ...] = ()
    image: str | None = None
    version: str | None = None

    @classmethod
    def read(cls, archive: zipfile.ZipFile, job: _Job, ran: tuple[_Step, ...], layout: Mapping[int, str] | str, /) -> _Trace:
        failed = frozenset(step.number for step in ran if step.conclusion in _FAILED)
        image, body = _logged(archive, ran, failed, layout)
        facts = {
            fact: value
            for line in takewhile(lambda line: line != "##[endgroup]", dropwhile(lambda line: line != "##[group]Runner Image", image))
            for fact, sep, value in (line.partition(": "),)
            if sep
        }
        return cls(
            job.id,
            tuple(
                sorted(
                    (
                        _Event(number, outcome, _KEY_END.split(content[event.end() :], maxsplit=1)[0])
                        for number, content in body
                        if (event := _EVENT.match(content)) and (outcome := event.lastgroup) is not None
                    ),
                    key=lambda event: event.step,
                )
            ),
            tuple(_Failure.read(step.number, [content for number, content in body if number == step.number]) for step in ran if step.number in failed),
            facts.get("Image"),
            facts.get("Version"),
        )


def _logged(archive: zipfile.ZipFile, ran: tuple[_Step, ...], failed: frozenset[int], layout: Mapping[int, str] | str, /) -> tuple[Iterable[str], tuple[tuple[int, str], ...]]:
    first = ran[0].number
    match layout:
        case str(member):
            text = archive.read(member).decode("utf-8", "replace")
            lines = (_ANSI.sub("", text) if "\x1b" in text else text).splitlines()
            bounds = tuple(
                _Bound(
                    step.number,
                    step.name,
                    (step.started_at - timedelta(seconds=1)).astimezone(UTC).strftime(_INSTANT),
                    ((step.completed_at or step.started_at) + timedelta(seconds=2)).astimezone(UTC).strftime(_INSTANT),
                )
                for step in ran
                if step.started_at
            )
            return (
                (content for number, content in _scanned(bounds, lines, lambda _: True) if number == first),
                tuple((number, content) for number, content in _scanned(bounds, lines, lambda line: bool(failed) or "Cache " in line) if failed or content.startswith("Cache "))
                if failed or "Cache " in text
                else (),
            )
        case steps:
            read = {number: _log_lines(raw) for number, member in steps.items() if b"Cache " in (raw := archive.read(member)) or number == first or number in failed}
            return read.get(first, ()), tuple((number, line) for number, lines in read.items() for line in lines)


class _Logs(msgspec.Struct, frozen=True, gc=False):
    attempt: int
    logs: _Archive
    traces: tuple[_Trace, ...] = ()
    missing: int = 0
    orphans: int = 0

    @classmethod
    def read(cls, content: bytes, attempt: int, jobs: Iterable[_Job], /) -> _Logs:
        running = tuple(
            (re.sub(r'[\\/:*?"<>|]', "_", job.name).encode("utf-16-le")[: 90 * 2].decode("utf-16-le", "replace").strip(), job, ran)
            for job in jobs
            if (ran := tuple(step for step in job.steps if step.conclusion != "skipped" and step.started_at)) and job.created_at - job.started_at <= timedelta(seconds=5)
        )
        named = Counter(name for name, _, _ in running)
        with zipfile.ZipFile(io.BytesIO(content)) as archive:
            members = tuple((*member.rpartition("/"), member) for member in archive.namelist())
            tops = tuple((hit[2], bool(hit[1]), member) for _, slash, file, member in members if not slash and (hit := _WHOLE_LOG.fullmatch(file)))
            nested = sorted((folder, int(hit[1]), member) for folder, slash, file, member in members if slash and (hit := _STEP_LOG.fullmatch(file)))
            repeated = Counter((folder, number) for folder, number, _ in nested)
            steps = {folder: {number: member for _, number, member in group if repeated[folder, number] == 1} for folder, group in groupby(nested, key=lambda entry: entry[0])}
            matched = tuple(
                (name, _Trace.read(archive, job, ran, layout))
                for name, job, ran in running
                if named[name] == 1
                for by_step in (steps.get(name, {}),)
                for files in (tuple(member for owner, legacy, member in tops if owner == name and not legacy) or tuple(member for owner, legacy, member in tops if owner == name and legacy),)
                for layout in ((by_step,) if by_step else files if len(files) == 1 else ())
            )
        found = {name for name, _, _ in tops} | steps.keys()
        return cls(attempt, _Archive.READ, tuple(trace for _, trace in matched), len(running) - len(matched), len(found - {name for name, _ in matched}))


class _Run(msgspec.Struct, frozen=True, gc=False):
    id: int
    name: str
    path: str
    event: str
    head_sha: str
    created_at: datetime
    updated_at: datetime
    display_title: str
    html_url: str
    repository: _Owner
    run_started_at: datetime | None = None
    run_attempt: int = 1
    head_branch: str | None = None
    head_repository: _Owner | None = None
    conclusion: str | None = None

    @property
    def api(self) -> str:
        return f"{self.repository.api}/actions/runs/{self.id}"

    async def attempted(self, gh: _GitHub, attempt: int, /) -> tuple[_Job, ...]:
        return tuple(msgspec.structs.replace(job, run_attempt=attempt) for job in await gh.paged(f"{self.api}/attempts/{attempt}/jobs", tuple[_Job, ...], key="jobs"))

    async def archived(self, gh: _GitHub, jobs: Iterable[_Job], attempt: int, /) -> _Logs:
        match await _tried(gh.request(f"{self.api}/attempts/{attempt}/logs"), _ApiError):
            case Ok(response):
                return catch(_Logs.read, exception=zipfile.BadZipFile)(response.content, attempt, jobs).default_value(_Logs(attempt, _Archive.REFUSED))
            case Error(_ApiError(status=HTTPStatus.NOT_FOUND | HTTPStatus.GONE)):
                return _Logs(attempt, _Archive.EXPIRED)
            case Error():
                return _Logs(attempt, _Archive.REFUSED)

    async def recorded(self, gh: _GitHub, directory: Path, /, *, wanted: bool) -> str:
        path = directory / f"{self.id}.json"
        kept = (await _tried(anyio.Path(path).read_bytes(), FileNotFoundError)).bind(catch(msgspec.json.Decoder(_Record).decode, exception=msgspec.DecodeError)).to_option()
        listed = (
            reused
            if (reused := kept.filter(lambda record: record.run.run_attempt == self.run_attempt).map(lambda record: record.jobs).to_optional()) is not None
            else await gh.paged(f"{self.api}/jobs", tuple[_Job, ...], key="jobs", params={"filter": "all"})
        )
        attempted = (
            (
                tuple(msgspec.structs.replace(job, run_attempt=1) for job in listed if job.run_attempt in {None, 1})
                if self.run_attempt == 1
                else tuple(chain.from_iterable(await anyio.amap(partial(self.attempted, gh), range(1, self.run_attempt + 1))))
            )
            if any(job.run_attempt is None for job in listed)
            else listed
        )
        jobs = tuple({job.id: job for job in attempted if job.run_attempt is not None and job.run_attempt <= self.run_attempt}.values())
        pulled = {entry.attempt: entry for record in kept.to_list() for entry in record.archives if entry.logs.settled}
        by_attempt = {attempt: tuple(group) for attempt, group in groupby(sorted(jobs, key=lambda job: job.run_attempt or 1), key=lambda job: job.run_attempt or 1)}
        missing = tuple(attempt for attempt in by_attempt if attempt not in pulled) if wanted else ()
        fetched = {
            attempt: msgspec.structs.replace(logs, traces=tuple(msgspec.structs.replace(trace, failures=tuple(_Failure(f.step, f.signature) for f in trace.failures)) for trace in logs.traces))
            for attempt, logs in zip(missing, await anyio.amap(lambda attempt: self.archived(gh, by_attempt[attempt], attempt), missing), strict=True)
        }
        record = _Record(self, jobs, tuple(pulled.get(attempt) or fetched.get(attempt) or _Logs(attempt, _Archive.UNREAD) for attempt in by_attempt))
        return f"{path}" if kept == Some(record) else await anyio.to_thread.run_sync(record.stored, path)

    async def diagnosed(self, gh: _GitHub, attempt: int, /) -> Iterator[str]:
        jobs = await self.attempted(gh, attempt)
        failed = tuple(job for job in jobs if job.conclusion in _FAILED)
        targets = tuple((job.id, step.number) for job in failed for step in job.steps if step.conclusion in _FAILED)
        logs, notes, exact = await anyio.gather(
            self.archived(gh, jobs, attempt),
            anyio.amap(
                lambda job: _tried(
                    gh.paged(f"{self.repository.api}/check-runs/{job.check_run_url.rsplit('/', 1)[-1] if job.check_run_url is not None else job.id}/annotations", tuple[_Annotation, ...]), _ApiError
                ),
                failed,
            ),
            anyio.amap(lambda key: _tried(gh.request("{}/actions/jobs/{}/steps/{}/logs".format(self.repository.api, *key)), _ApiError), targets),
        )
        traces = {trace.job: trace for trace in logs.traces}
        captured = {(trace.job, f.step): f for trace in logs.traces for f in trace.failures} | {
            (job, number): f for (job, number), sent in zip(targets, exact, strict=True) for response in sent.to_option().to_list() if (f := _Failure.read(number, _log_lines(response.content))).lines
        }
        blocks = {key: tuple(_VARYING.sub("#", line) for line in f.lines) for key, f in captured.items() if f.lines}
        names = {job.id: job.name for job in failed}
        repeats = {block: {job: names[job] for job, number in targets if blocks.get((job, number)) == block} for block in dict.fromkeys(blocks[key] for key in targets if key in blocks)}
        rows = [
            {"name": job.name, "result": job.conclusion, "runner": ",".join(job.labels), "image": trace.image, "version": trace.version}
            | {"queue": job.started_at - job.created_at, "duration": (job.completed_at or job.started_at) - job.started_at}
            | {
                "step": [
                    {"number": step.number, "name": step.name, "result": step.conclusion, "signature": f.signature, "jobs": len(same) if len(same) > 1 else 0}
                    | {"same": "" if owner == job.id else same[owner], "cut": f.length - len(f.lines) if owner == job.id else 0, "log": [line for line in f.lines if owner == job.id and line.strip()]}
                    for step in job.steps
                    if step.conclusion in _FAILED
                    for f in (captured.get((job.id, step.number), _Failure(step.number, "")),)
                    for same in (repeats.get(blocks.get((job.id, step.number), ()), {}),)
                    for owner in (next(iter(same), job.id),)
                ],
                "annotation": held.map(
                    lambda held: [{"place": f"{note.path}:{note.start_line}", "level": note.annotation_level, "message": note.message.partition("\n")[0]} for note in held]
                ).default_with(lambda error: [{"gap": "refused", "status": error.status}]),
            }
            for job, held in zip(failed, notes, strict=True)
            for trace in (traces.get(job.id, _Trace(job.id)),)
        ]
        ran = tuple(job for job in jobs if job.conclusion != "skipped")
        started = self.run_started_at or self.created_at
        first = min((job.created_at for job in ran), default=started)
        last = max((job.completed_at or job.started_at for job in ran), default=first)
        url = self.html_url.rstrip("/")
        step_names = {(job.id, step.number): step.name for job in jobs if job.id in traces for step in job.steps}
        return chain(
            _lines(
                "run",
                {"id": self.id, "name": self.name, "result": self.conclusion, "attempt": attempt if attempt > 1 else 0, "event": self.event, "branch": self.head_branch}
                | {
                    "commit": self.head_sha[:9],
                    "title": self.display_title,
                    "url": f"{url}/attempts/{attempt}" if url.endswith(f"/runs/{self.id}") else url,
                    "pending": first - started,
                    "wall": last - first,
                    "gap": [
                        {"gap": gap, "n": n, "cause": cause}
                        for gap, n, cause in (("logs", 1, logs.logs), ("jobs", logs.missing, "nolog"), ("files", logs.orphans, "nojob"))
                        if n and cause != _Archive.READ
                    ],
                },
            ),
            _lines("jobs:", {"n": f"{len(jobs)}", **Counter(f"{job.conclusion}" for job in jobs)}),
            _section("failed", rows),
            _section(
                "caches",
                [
                    {"job": job.name, "step": event.step, "name": step_names.get((job.id, event.step), ""), "outcome": event.outcome, "key": event.key}
                    for job in jobs
                    if job.id in traces
                    for event in traces[job.id].events
                ],
            ),
        )


class _RunPage(msgspec.Struct, frozen=True, gc=False):
    workflow_runs: tuple[_Run, ...]
    total_count: int


class _Record(msgspec.Struct, frozen=True, gc=False):
    run: _Run
    jobs: tuple[_Job, ...]
    archives: tuple[_Logs, ...] = ()

    def stored(self, path: Path, /) -> str:
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f".{path.name}.", delete_on_close=False) as stage:
            stage.write(msgspec.json.encode(self))
            stage.close()
            Path(stage.name).replace(path)
        return f"{path}"


class _Repository(_Owner, frozen=True, gc=False):
    default_branch: str
    private: bool

    async def history(self, gh: _GitHub, /, *, workflow: str, runs: int, logs: int, branch: str, event: str) -> Iterator[str]:
        base = f"{self.api}/actions"
        store = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "github-actions"
        directory = (store if gh.host == "github.com" else store / gh.host) / self.full_name
        filters = {key: value for key, value in (("branch", branch), ("event", event)) if value}
        (found, total), caches, usage, limit = await anyio.gather(
            gh.folded(
                f"{base}/workflows/{quote(workflow, safe='')}/runs" if workflow else f"{base}/runs",
                msgspec.json.Decoder(_RunPage),
                lambda held, page: (fst(held) | {run.id: run for run in page.workflow_runs}, page.total_count),
                (frozendict[int, _Run](), 0),
                params={"status": "completed", "exclude_pull_requests": "true", **filters},
                until=lambda held: len(fst(held)) >= runs,
            ),
            _tried(gh.paged(f"{base}/caches", tuple[_Cache, ...], key="actions_caches"), _ApiError),
            _tried(gh.json(f"{base}/cache/usage", _Usage), _ApiError),
            _tried(gh.json(f"{base}/cache/storage-limit", _Limit), _ApiError),
        )
        listed = tuple(found.values())[:runs]
        wanted = frozenset(run.id for run in listed[:logs])
        outcomes = await anyio.amap(lambda run: _tried(run.recorded(gh, directory, wanted=run.id in wanted), _ApiError), listed)
        refused = Counter(
            (noun, error.status) for noun, outcome in chain(zip(repeat("runs"), outcomes), (("caches", caches), ("usage", usage), ("limit", limit))) for error in outcome.swap().to_option().to_list()
        )
        gap = [{"gap": noun, "n": n, "cause": "refused", "status": status} for (noun, status), n in refused.items()]
        head = {"repo": self.full_name, "workflow": workflow, **filters, "n": len(listed), "total": f"{total}{'+' * (total >= _LISTED)}" if total > len(listed) else "", "gap": gap}
        files = [path for outcome in outcomes for path in outcome.to_option().to_list()]
        entries = caches.default_value(())
        match files:
            case []:
                return _lines("runs", head)
            case _:
                (_, [window]), *sections, (label, stores) = self.tabulated(files, wanted, entries)
                await anyio.to_thread.run_sync(
                    lambda: seq.iter(partial(Path.unlink, missing_ok=True))(sorted((path for path in directory.glob("*.json") if path.stem.isdigit()), key=lambda path: int(path.stem))[:-_LISTED])
                )
                return chain(
                    _lines("runs", head),
                    _lines("window:", window),
                    *starmap(_section, sections),
                    _section(
                        label,
                        stores,
                        entries=len(entries),
                        size=usage.map(lambda held: f"{held.active_caches_size_in_bytes / 2**30:.1f}GiB").default_value(""),
                        limit=limit.map(lambda held: f"{held.max_cache_size_gb}GB").default_value(""),
                    ),
                )

    def tabulated(self, files: Sequence[str], wanted: frozenset[int], entries: tuple[_Cache, ...], /) -> tuple[tuple[str, list[dict[str, object]]], ...]:
        with duckdb.connect(config={"TimeZone": "UTC"}) as database:
            database.execute("SET VARIABLE failed = $1", [sorted(_FAILED)]).execute("SET VARIABLE private = $1", [self.private]).execute("SET VARIABLE ref = $1", [f"refs/heads/{self.default_branch}"])
            database.execute(
                "CREATE TABLE records AS FROM read_json($files, columns = $columns) SELECT * REPLACE (if(list_contains($wanted, run.id), archives, NULL) AS archives)",
                {"files": files, "wanted": sorted(wanted), "columns": {field.name: _column(msgspec.inspect.type_info(field.type)) for field in msgspec.structs.fields(_Record)}},
            )
            database.execute(";".join(f"CREATE TABLE {name} AS {query}" for name, query in _TABLES.items()))
            database.execute(f"CREATE TABLE caches AS SELECT unnest($1::{_column(msgspec.inspect.type_info(tuple[_Cache, ...]))}, max_depth := 2)", [msgspec.to_builtins(entries)])
            split = {key: _KEY_PART.findall(key) for (key,) in database.sql("FROM caches SELECT key UNION FROM events SELECT key").fetchall()}
            shapes = reduce(partial(_widened, split), range(max(map(len, split.values()), default=0)), dict.fromkeys(split, ""))
            database.execute("CREATE TABLE shapes AS SELECT unnest($1::VARCHAR[]) AS key, unnest($2::VARCHAR[]) AS shape", [list(shapes), list(shapes.values())])
            return tuple((name, database.sql(query).to_dicts()) for name, query in _SECTIONS.items())


# --- [ERRORS] ---------------------------------------------------------------------------


@dataclass
class _ApiError(Exception):
    call: str
    status: int
    reason: str
    returncode: int = 1


# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class _GitHub:
    host: str
    client: httpx2.AsyncClient
    limiter: anyio.CapacityLimiter

    @classmethod
    @asynccontextmanager
    async def connected(cls, host: str, /) -> AsyncGenerator[_GitHub]:
        name = (host or os.environ.get("GH_HOST", "")).strip().casefold() or "github.com"
        cloud = name == "github.com" or name.endswith(".ghe.com")
        token = await _ran(lambda raw: raw.decode("utf-8", "replace").strip(), "gh", "auth", "token", "--hostname", name)
        async with httpx2.AsyncClient(
            base_url=f"https://api.{name}" if cloud else f"https://{name}/api/v3",
            headers={"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2026-03-10" if cloud else "2022-11-28"} | ({"Authorization": f"Bearer {token}"} if token else {}),
            follow_redirects=True,
            timeout=30.0,
        ) as client:
            yield cls(name, client, anyio.CapacityLimiter(8))

    async def request(self, url: str, /, *, params: Mapping[str, str | int] | None = None, attempt: int = 0) -> httpx2.Response:
        async with self.limiter:
            sent = await _tried(self.client.get(url, params=params), httpx2.TransportError)
        match sent:
            case Ok(httpx2.Response(is_error=False) as response):
                return response
            case Ok(httpx2.Response(status_code=code, headers=headers)) if attempt < 2 and (
                code >= HTTPStatus.INTERNAL_SERVER_ERROR or code == HTTPStatus.TOO_MANY_REQUESTS or (code == HTTPStatus.FORBIDDEN and "retry-after" in headers)
            ):
                header = headers.get("retry-after", "")
                await anyio.sleep(delay if header.replace(".", "", 1).isdigit() and 0.0 <= (delay := float(header)) <= 60.0 else float(attempt + 1))
                return await self.request(url, params=params, attempt=attempt + 1)
            case Error() if attempt < 2:
                await anyio.sleep(attempt + 1)
                return await self.request(url, params=params, attempt=attempt + 1)
            case Ok(response):
                described = catch(msgspec.json.Decoder(_Message).decode, exception=msgspec.DecodeError)(response.content).map(lambda body: body.message.strip()).default_value("")
                raise _ApiError(url, response.status_code, described or response.text.strip()[:200] or response.reason_phrase)
            case Error(error):
                raise _ApiError(url, 0, str(error)) from error

    async def json[T](self, url: str, kind: TypeForm[T], /, *, params: Mapping[str, str | int] | None = None) -> T:
        return _decoded(await self.request(url, params=params), msgspec.json.Decoder(kind))

    async def folded[S, P](
        self,
        url: str,
        decoder: msgspec.json.Decoder[P],
        step: Callable[[S, P], S],
        state: S,
        /,
        *,
        key: str | None = None,
        params: Mapping[str, str | int] = frozendict(),
        until: Callable[[S], bool] = lambda _: False,
    ) -> S:
        response = await self.request(url, params={"per_page": 100, **params})
        held = step(state, _decoded(response, decoder, key=key))
        match response.links, until(held):
            case ({"next": {"url": str(link)}}, False) if (following := response.url.join(link)).scheme == self.client.base_url.scheme and following.netloc == self.client.base_url.netloc:
                return await self.folded(str(following), decoder, step, held, key=key, until=until)
            case ({"next": {"url": str()}}, False):
                raise _ApiError(url, response.status_code, "Pagination link leaves the API host")
            case _:
                return held

    async def paged[T](self, url: str, kind: TypeForm[tuple[T, ...]], /, *, key: str | None = None, params: Mapping[str, str | int] = frozendict()) -> tuple[T, ...]:
        return await self.folded(url, msgspec.json.Decoder(kind), lambda held, items: (*held, *items), tuple[T, ...](), key=key, params=params)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FAILURE]


async def _tried[T, E: BaseException](call: Awaitable[T], /, *kinds: type[E]) -> Result[T, E]:
    try:
        return Ok(await call)
    except kinds as error:
        return Error(error)


async def _ran[T](decode: Callable[[bytes], T], /, *command: str) -> T:
    match (await _tried(anyio.run_process(command), subprocess.CalledProcessError, OSError)).bind(lambda done: catch(decode, exception=msgspec.DecodeError)(done.stdout)):
        case Ok(value):
            return value
        case Error(subprocess.CalledProcessError(returncode=code, stderr=bytes(stderr)) as error):
            raise _ApiError(shlex.join(command), 0, stderr.decode("utf-8", "replace").strip(), returncode=code) from error
        case Error(error):
            raise _ApiError(shlex.join(command), 0, str(error)) from error


def _decoded[T](response: httpx2.Response, decoder: msgspec.json.Decoder[T], /, *, key: str | None = None) -> T:
    payload = Ok(msgspec.Raw(response.content)) if key is None else catch(_RAW_MAP.decode, exception=msgspec.DecodeError)(response.content).map(lambda fields: fields.get(key, msgspec.Raw(b"null")))
    match payload.bind(catch(decoder.decode, exception=msgspec.DecodeError)):
        case Ok(value):
            return value
        case Error(error):
            raise _ApiError(str(response.url), response.status_code, str(error)) from error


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
        case str() if _QUOTED.search(value):
            return msgspec.json.encode(value).decode()
        case _:
            return f"{value}"


def _lines(label: str, row: Mapping[str, object], indent: str = "", /) -> Iterator[str]:
    children = {name: value for name, value in row.items() if isinstance(value, list) and not isinstance(next(iter(value), 0.0), float)}
    (_, reference), *fields = ((name, _text(value)) for name, value in row.items() if name not in children)
    yield indent + " ".join(part for part in (label, reference, *(f"{name}={text}" for name, text in fields if text)) if part)
    yield from (
        line
        for name, held in children.items()
        for child in held
        for line in (_lines(name, msgspec.convert(child, dict[str, object]), f"{indent}  ") if isinstance(child, dict) else (f"{indent}  {name}: {child}",))
    )


def _section(label: str, rows: Sequence[Mapping[str, object]], /, **fields: object) -> Iterator[str]:
    yield from _lines(f"{label}:", {"n": f"{len(rows)}", **fields, "cut": max(len(rows) - _SHOWN, 0)})
    yield from (line for row in rows[:_SHOWN] for line in _lines("", row, "  "))


# --- [LOGS]


def _log_lines(raw: bytes, /) -> list[str]:
    text = raw.decode("utf-8", "replace")
    return _STAMP.sub("", _ANSI.sub("", text) if "\x1b" in text else text).splitlines()


def _stamped(line: str, /) -> tuple[str | None, str]:
    match _STAMP.match(line):
        case re.Match() as stamp:
            return f"{stamp[1]}.{(stamp[2] or '').ljust(6, '0')[:6]}", line[stamp.end() :]
        case _:
            return None, line


def _advanced(bounds: tuple[_Bound, ...], state: tuple[tuple[_Bound, ...], int], line: str, /) -> tuple[tuple[_Bound, ...], int]:
    match state, "##[" in line or line.endswith("Post job cleanup."):
        case _, False:
            return state
        case (opened, depth), True:
            stamp, content = _stamped(line)
            nested = depth + content.startswith("##[start-action") - content.startswith("##[end-action")
            name = content.removeprefix("##[group]")
            opens = nested == 0 and (content.startswith("##[group]Run ") or content == "Post job cleanup.")
            following = (bound for bound in bounds if bound.number > opened[-1].number and bound.holds(stamp))
            return (*opened, *(nsmallest(1, following, key=lambda bound: (bound.name != name, bound.name == "Wait" or bound.name.startswith("Wait for all background "))) if opens else ())), nested


def _scanned(bounds: tuple[_Bound, ...], lines: Sequence[str], relevant: Callable[[str], bool], /) -> Iterator[tuple[int, str]]:
    return (
        (next((bound.number for bound in reversed(opened) if bound.holds(stamp)), opened[-1].number), content)
        for (opened, _), line in zip(islice(accumulate(lines, partial(_advanced, bounds), initial=(bounds[:1], 0)), 1, None), lines, strict=True)
        if relevant(line)
        for stamp, content in (_stamped(line),)
    )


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


def _widened(split: Mapping[str, Sequence[str]], shapes: Mapping[str, str], position: int, /) -> dict[str, str]:
    seen = {
        shape: {part for _, part in group} for shape, group in groupby(sorted((shapes[key], part) for key, parts in split.items() for part in parts[position : position + 1]), key=lambda pair: pair[0])
    }
    return {key: shape + "".join("*" if len(seen[shape]) > 1 and any(c.isdigit() for c in part) else part for part in split[key][position : position + 1]) for key, shape in shapes.items()}


async def _located(target: str, run: re.Match[str] | None, /) -> tuple[str, str]:
    match run or _REPO.fullmatch(target):
        case re.Match() as located if located["repo"]:
            return located["repo"], located["host"] or ""
        case _ if run or target in {"", "{owner}/{repo}"}:
            view = await _ran(msgspec.json.Decoder(_View).decode, "gh", "repo", "view", "--json", "nameWithOwner,url")
            return view.name_with_owner, urlparse(view.url).hostname or ""
        case _:
            raise _ApiError("target", 0, f"Invalid repository, run ID, or run URL: {target}")


# --- [COMPOSITION] ----------------------------------------------------------------------

app = App(help=__doc__)


@app.default
async def report(
    target: str = "",
    /,
    *,
    workflow: str = "",
    runs: Annotated[int, Parameter(validator=validators.Number(gte=1, lte=_LISTED))] = 100,
    logs: Annotated[int, Parameter(validator=validators.Number(gte=0, lte=_LISTED))] = 50,
    branch: str = "",
    event: str = "",
) -> Iterator[str]:
    """Report GitHub Actions run history or one run's failures.

    Args:
        target: Repository as owner/name, run id, run URL, or attempt URL, else the working folder's repository.
        workflow: Workflow file name or id.
        runs: Newest completed runs.
        logs: Newest runs among them with log archives read.
        branch: Branch of the runs.
        event: Triggering event of the runs.

    Returns:
        Report lines.
    """
    stripped = re.split(r"[?#]", target, maxsplit=1)[0]
    run = _RUN_URL.fullmatch(stripped)
    repo, host = await _located(stripped, run)
    async with _GitHub.connected(host) as gh:
        match run:
            case re.Match():
                base = f"repos/{repo}/actions/runs/{run['run']}"
                fetched = await gh.json(f"{base}/attempts/{run['attempt']}" if run["attempt"] else base, _Run, params={"exclude_pull_requests": "true"})
                return await fetched.diagnosed(gh, int(run["attempt"] or fetched.run_attempt))
            case None:
                return await (await gh.json(f"repos/{repo}", _Repository)).history(gh, workflow=workflow, runs=runs, logs=logs, branch=branch, event=event)


@app.meta.default
async def session(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)]) -> int:
    """Print one report, or the call that refused it.

    Returns:
        Exit status, the refused call's own for a failed command.
    """
    command, bound, _ = app.parse_args(tokens)
    match await _tried(command(*bound.args, **bound.kwargs), _ApiError, ExceptionGroup):
        case Ok(lines):
            sys.stdout.writelines(f"{line}\n" for line in lines)
            return 0
        case Error(_ApiError() as error) | Error(ExceptionGroup(exceptions=(_ApiError() as error,))):
            sys.stdout.writelines(f"{line}\n" for line in _lines("failed", {"call": error.call, "status": error.status, "reason": error.reason}))
            return error.returncode
        case Error(error):
            raise error


if __name__ == "__main__":
    app.meta()
