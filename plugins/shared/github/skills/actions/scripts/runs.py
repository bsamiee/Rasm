#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "duckdb", "httpx2", "msgspec"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports GitHub Actions run history or one run's failures."""

from datetime import datetime, timedelta, UTC
import os
import re
import sys
lazy import argparse
lazy from collections import Counter, defaultdict
lazy from collections.abc import Awaitable, Iterable, Iterator, Mapping, Sequence
lazy from http import HTTPStatus
lazy import io
lazy from itertools import chain, dropwhile, starmap, takewhile
lazy from pathlib import Path
lazy import ssl
lazy import subprocess
lazy import tempfile
lazy from typing import Self, TypeForm
lazy from urllib.parse import quote, urlparse
lazy import zipfile

import msgspec
lazy import anyio
lazy import duckdb
lazy import httpx2

# --- [CONSTANTS] ------------------------------------------------------------------------

_FAILED = frozenset({"failure", "timed_out", "startup_failure"})
_SHOWN = 20
_LISTED = 1000
_RAW_MAP = msgspec.json.Decoder(dict[str, msgspec.Raw])
_VARYING = re.compile(r"[0-9a-f]*\d[0-9a-f]*(?:\.\d+)*")
_EVENT = re.compile(r"(?:(?P<partial>Cache hit for restore-key)|(?P<hit>Cache hit for)|(?P<miss>Cache not found for input keys)|(?P<saved>Cache saved with key)): ")
_ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_STAMP = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?Z ?", re.MULTILINE)
_KEYED = re.compile(r"[\W_]+")
_QUOTED = re.compile(r'[\s="]')
_TABLES = frozendict({
    "runs": "SELECT unnest(run), logs, missing, orphans, coalesce(run.head_repository.full_name, '') || ':' || coalesce(run.head_branch, '') AS line, regexp_extract(run.path, '([^/@]+)(@.*)?$', 1) AS workflow FROM records",
    "traces": "SELECT unnest(traces, max_depth := 2) FROM records",
    "events": "SELECT job, unnest(events, max_depth := 2) FROM traces",
    "failures": "SELECT job, unnest(failures, max_depth := 2) FROM traces",
    "work": """SELECT j.*, r.workflow, r.head_sha AS sha, r.line, epoch(j.completed_at - j.started_at) AS seconds, epoch(j.started_at - j.created_at) AS queue, min(j.run_attempt) OVER (PARTITION BY j.run_id) AS opening,
        epoch(j.created_at - min(j.created_at) OVER (PARTITION BY j.run_id, j.run_attempt)) AS start, j.conclusion = 'skipped' AS skipped, NOT skipped AND queue >= -5 AND j.completed_at IS NOT NULL AS ran,
        coalesce(list_contains(getvariable('failed'), j.conclusion), false) AS failed FROM (SELECT unnest(jobs, max_depth := 2) FROM records) j JOIN runs r ON r.id = j.run_id""",
    "jobs": """WITH spread AS (SELECT f.signature FROM failures f JOIN work w ON w.id = f.job GROUP BY ALL HAVING count(DISTINCT w.line) >= 2 AND count(DISTINCT w.sha) >= 2),
        priced AS (SELECT w.id, arg_min(CASE WHEN getvariable('private') THEN s.rate ELSE s.public END, s.rank) AS rate FROM work w, unnest(w.labels) AS l(label) JOIN (VALUES
          (0, 'self-hosted', 0.0, 0.0), (1, 'ubuntu-slim', 0.002, 0.0), (2, 'ubuntu-.+-arm', 0.005, 0.0), (3, 'ubuntu-.+', 0.006, 0.0), (4, 'windows-.+', 0.010, 0.0),
          (5, 'macos-.+-xlarge', 0.102, 0.102), (6, 'macos-.+-large', 0.077, 0.077), (7, 'macos-.+', 0.062, 0.0)) s(rank, label, rate, public) ON regexp_full_match(l.label, s.label) GROUP BY w.id)
        SELECT w.*, ceil(w.seconds / 60) AS minutes, ceil(w.seconds / 60) * p.rate::DOUBLE AS cost, t.image, t.version, EXISTS (FROM events e WHERE e.job = w.id AND e.outcome = 'miss') AS cold,
          w.failed AND EXISTS (FROM work l WHERE l.run_id = w.run_id AND l.name = w.name AND l.run_attempt > w.run_attempt AND l.conclusion = 'success') AS retried,
          w.failed AND EXISTS (FROM failures f JOIN spread USING (signature) WHERE f.job = w.id) AS spread FROM work w LEFT JOIN priced p USING (id) LEFT JOIN traces t ON t.job = w.id""",
    "spans": """SELECT r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion, CASE WHEN any_value(j.opening) = 1 THEN epoch(min(j.created_at) - r.created_at) END AS pending,
        epoch(max(j.completed_at) - min(j.created_at)) AS wall, bool_and(j.conclusion = 'success') AS clean, bool_or(j.failed) AS red, max(j.completed_at) AS ended, arg_max(j.name, j.completed_at) AS last
        FROM runs r JOIN jobs j ON j.run_id = r.id AND j.ran AND j.run_attempt = j.opening GROUP BY r.id, r.workflow, r.line, r.created_at, r.updated_at, r.conclusion""",
})
_SECTIONS = frozendict({
    "window": """SELECT strftime(min(created_at), '%Y-%m-%dT%H:%MZ') || '..' || strftime(max(created_at), '%Y-%m-%dT%H:%MZ') AS window,
        count(*) FILTER (run_attempt = 1 AND conclusion = 'success') || '/' || count(*) FILTER (conclusion = 'success' OR list_contains(getvariable('failed'), conclusion)) AS first_attempt,
        (SELECT sum(cost) FROM jobs WHERE ran) AS cost, (SELECT sum(minutes)::BIGINT FROM jobs WHERE ran) AS minutes, (SELECT sum(minutes)::BIGINT FROM jobs WHERE ran AND cost > 0) AS billed,
        (SELECT list({conclusion: conclusion, n: n} ORDER BY n DESC) FROM (SELECT conclusion, count(*) AS n FROM runs GROUP BY ALL)) AS conclusion,
        (SELECT list({gap: gap, n: n, cause: cause}) FROM (SELECT 'logs' AS gap, count(*) AS n, CASE logs WHEN 'unread' THEN '--logs' ELSE logs END AS cause FROM runs WHERE logs <> 'read' GROUP BY ALL
          UNION ALL FROM (VALUES ('runs', (SELECT count(*) FROM runs r WHERE NOT EXISTS (FROM work w WHERE w.run_id = r.id)), 'nojobs'), ('jobs', (SELECT sum(missing) FROM runs), 'nolog'),
            ('files', (SELECT sum(orphans) FROM runs), 'nojob'), ('cost', (SELECT count(*) FROM jobs WHERE ran AND cost IS NULL), 'unpriced')) WHERE col1 > 0)) AS gap FROM runs""",
    "workflows": """WITH RECURSIVE decided AS (SELECT *, conclusion = 'success' AS green, lag(conclusion = 'success') OVER (PARTITION BY workflow, line ORDER BY created_at) AS before FROM spans WHERE red OR conclusion = 'success'),
        heads AS (SELECT h.workflow, epoch((SELECT min(g.updated_at) FROM decided g WHERE g.workflow = h.workflow AND g.line = h.line AND g.green AND (g.id = h.id OR g.created_at > h.created_at)) - h.ended) AS recovery FROM decided h WHERE h.red AND coalesce(h.before, true)),
        recoveries AS (SELECT workflow, quantile_cont(recovery, [0.5, 0.9]) AS to_green, count(*) AS red, count(*) FILTER (recovery IS NULL) AS open FROM heads GROUP BY ALL),
        lasts AS (SELECT workflow, list({job: last, n: n} ORDER BY n DESC, last) AS last FROM (SELECT workflow, last, count(*) AS n FROM spans WHERE clean GROUP BY ALL) GROUP BY ALL),
        links AS (SELECT j.run_id, j.id, j.name, j.created_at, j.completed_at FROM jobs j JOIN spans s ON s.id = j.run_id AND s.clean WHERE j.ran AND j.run_attempt = j.opening),
        hop(run_id, id, name, created_at, depth) AS (SELECT run_id, arg_max(id, completed_at), arg_max(name, completed_at), arg_max(created_at, completed_at), 0 FROM links GROUP BY run_id UNION ALL
          SELECT h.run_id, arg_max(l.id, l.completed_at), arg_max(l.name, l.completed_at), arg_max(l.created_at, l.completed_at), h.depth + 1
          FROM hop h JOIN links l ON l.run_id = h.run_id AND l.created_at < h.created_at AND l.completed_at <= h.created_at + INTERVAL 3 SECONDS GROUP BY h.run_id, h.depth),
        walked AS (SELECT run_id, string_agg(name, ' > ' ORDER BY depth DESC) AS jobs FROM hop GROUP BY ALL),
        paths AS (SELECT workflow, list({jobs: jobs, n: n} ORDER BY n DESC, jobs) AS path FROM (SELECT s.workflow, w.jobs, count(*) AS n FROM walked w JOIN spans s ON s.id = w.run_id GROUP BY ALL) GROUP BY ALL)
        SELECT workflow, count(*) AS n, quantile_cont(pending, [0.5, 0.9]) AS pending, count(*) FILTER (pending > 60) AS waited, quantile_cont(wall, [0.5, 0.9]) FILTER (clean) AS wall,
          any_value(to_green) AS to_green, any_value(red_) AS red, any_value(open) AS open, any_value(last_) AS last, any_value(path) AS path FROM spans
        LEFT JOIN (SELECT * RENAME (red AS red_) FROM recoveries) USING (workflow) LEFT JOIN (SELECT * RENAME (last AS last_) FROM lasts) USING (workflow) LEFT JOIN paths USING (workflow) GROUP BY workflow ORDER BY n DESC, 1""",
    "failures": """SELECT f.signature, count(*) AS n, count(DISTINCT j.run_id) AS runs, count(DISTINCT j.sha) AS commits, count(DISTINCT j.line) AS branches, count(*) FILTER (j.retried) AS reruns,
        count(DISTINCT j.name) AS jobs, mode(j.name) AS job, min(j.run_id) AS first, max(j.run_id) AS last FROM failures f JOIN jobs j ON j.id = f.job WHERE f.signature <> '' GROUP BY f.signature ORDER BY n DESC, 1""",
    "jobs": """WITH timed AS (SELECT workflow, name, min(number) AS number, step, quantile_cont(seconds, [0.5, 0.9]) AS duration FROM (SELECT workflow, job AS name, number, regexp_replace(name, '[0-9a-f]{16,}', '*', 'g') AS step,
          epoch(completed_at - started_at) AS seconds FROM (SELECT workflow, name AS job, unnest(steps, max_depth := 2) FROM jobs WHERE ran AND conclusion = 'success') WHERE conclusion IS DISTINCT FROM 'skipped' AND started_at IS NOT NULL) GROUP BY workflow, name, step),
        tails AS (SELECT workflow, name, quantile_cont(seconds, 0.9) AS p90 FROM jobs WHERE ran AND conclusion = 'success' GROUP BY ALL),
        steps AS (SELECT workflow, name, list({number: number, name: step, duration: duration} ORDER BY number) AS step FROM timed JOIN tails USING (workflow, name) WHERE duration[2] >= 0.1 * p90 GROUP BY ALL),
        versions AS (SELECT workflow, name, image, version, count(*) AS n, quantile_cont(seconds, [0.5, 0.9]) FILTER (conclusion = 'success') AS duration FROM jobs WHERE ran AND version IS NOT NULL GROUP BY workflow, name, image, version QUALIFY count(*) OVER (PARTITION BY workflow, name) >= 2),
        images AS (SELECT workflow, name, list({image: image, version: version, n: n, duration: duration} ORDER BY version) AS image FROM versions GROUP BY ALL)
        SELECT name, CASE WHEN count(*) OVER () > count(*) OVER (PARTITION BY workflow) THEN workflow END AS workflow, string_agg(DISTINCT array_to_string(labels, ','), ';') FILTER (ran) AS runner,
          count(*) FILTER (ran) AS n, quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success') AS duration, to_seconds(max(seconds) FILTER (ran AND conclusion = 'success')) AS max,
          quantile_cont(queue, [0.5, 0.9]) FILTER (ran) AS queue, quantile_cont(start, [0.5, 0.9]) FILTER (ran AND run_attempt = opening) AS start, count(*) FILTER (ran AND failed) AS failed,
          count(*) FILTER (ran AND conclusion = 'cancelled') AS cancelled, count(*) FILTER (ran AND (retried OR spread)) AS flaky, count(*) FILTER (skipped AND run_attempt = opening) AS skipped,
          (sum(minutes) FILTER (ran))::BIGINT AS minutes, sum(cost) FILTER (ran) AS cost, any_value(step) AS step, list_filter([{n: count(*) FILTER (ran AND cold),
          duration: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND cold), warm: quantile_cont(seconds, [0.5, 0.9]) FILTER (ran AND conclusion = 'success' AND NOT cold)}], lambda row: row.n > 0) AS cold,
          any_value(i.image) AS image FROM jobs LEFT JOIN steps USING (workflow, name) LEFT JOIN images i USING (workflow, name) GROUP BY workflow, name ORDER BY duration[2] DESC NULLS LAST, n DESC, 1""",
    "caches": """WITH stored AS (SELECT shape, count(*) AS entries, sum(size_in_bytes) AS size, count(*) FILTER (ref <> getvariable('ref')) AS other FROM caches JOIN shapes USING (key) GROUP BY ALL),
        read AS (SELECT shape, count(*) FILTER (outcome = 'hit') AS hit, count(*) FILTER (outcome = 'partial') AS partial, count(*) FILTER (outcome = 'miss') AS miss, count(*) FILTER (outcome = 'saved') AS saved FROM events JOIN shapes USING (key) GROUP BY ALL)
        SELECT shape, entries, replace(format_bytes(size::BIGINT), ' ', '') AS size, other, hit, partial, miss, saved FROM stored FULL JOIN read USING (shape) ORDER BY stored.size DESC NULLS LAST, coalesce(miss, 0) + coalesce(partial, 0) DESC, 1""",
})

# --- [MODELS] ---------------------------------------------------------------------------


class _Step(msgspec.Struct, frozen=True, gc=False):
    name: str
    number: int
    conclusion: str | None = None
    started_at: datetime | None = None
    completed_at: datetime | None = None


class _Job(msgspec.Struct, frozen=True, gc=False):
    id: int
    run_id: int
    run_attempt: int
    name: str
    created_at: datetime
    started_at: datetime
    conclusion: str | None = None
    completed_at: datetime | None = None
    labels: tuple[str, ...] = ()
    steps: tuple[_Step, ...] = ()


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
    conclusion: str | None = None


class _Cache(msgspec.Struct, frozen=True, gc=False):
    key: str
    ref: str
    size_in_bytes: int


class _Event(msgspec.Struct, frozen=True, gc=False):
    step: int
    outcome: str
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


class _Logs(msgspec.Struct, frozen=True, gc=False):
    logs: str
    traces: tuple[_Trace, ...] = ()
    missing: int = 0
    orphans: int = 0


class _Record(_Logs, frozen=True, gc=False, kw_only=True):
    run: _Run
    jobs: tuple[_Job, ...]


# --- [ERRORS] ---------------------------------------------------------------------------


class _ApiError(Exception):
    def __init__(self, call: str, status: int, reason: str, /, *, returncode: int = 1) -> None:
        super().__init__(reason)
        self.call, self.status, self.reason, self.returncode = call, status, reason, returncode


# --- [SERVICES] -------------------------------------------------------------------------


async def _run_cmd(*cmd: str) -> bytes:
    try:
        return (await anyio.run_process(cmd)).stdout
    except subprocess.CalledProcessError as error:
        raise _ApiError(" ".join(cmd), 0, error.stderr.decode("utf-8", "replace").strip() if isinstance(error.stderr, bytes) else f"{error}", returncode=error.returncode) from error
    except OSError as error:
        raise _ApiError(" ".join(cmd), 0, f"{error}") from error


class _GitHub:
    __slots__ = ("_client", "_host", "_limiter")

    def __init__(self, host: str = "", /) -> None:
        self._host = (host or os.environ.get("GH_HOST", "")).strip().casefold()
        base = "https://api.github.com" if self._host in {"", "github.com"} else f"https://api.{self._host}" if self._host.endswith(".ghe.com") else f"https://{self._host}/api/v3"
        self._client = httpx2.AsyncClient(
            base_url=base, headers={"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}, verify=ssl.create_default_context(), follow_redirects=True, timeout=30.0
        )
        self._limiter = anyio.CapacityLimiter(8)

    async def __aenter__(self) -> Self:
        ent = self._host not in {"", "github.com"}
        names = ("GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN") if ent else ("GH_TOKEN", "GITHUB_TOKEN")
        args = ("--hostname", self._host) if ent else ()
        if token := next((v for n in names if (v := os.environ.get(n, "").strip())), "") or (await _run_cmd("gh", "auth", "token", *args)).decode("utf-8", "replace").strip():
            self._client.headers["Authorization"] = f"Bearer {token}"
        await self._client.__aenter__()
        return self

    async def __aexit__(self, *_: object) -> None:
        await self._client.aclose()

    async def request(self, url: str, /, *, params: Mapping[str, str | int] | None = None) -> httpx2.Response:
        attempt = 0
        while True:
            try:
                async with self._limiter:
                    res = await self._client.get(url, params=params)
            except httpx2.TransportError as error:
                if (attempt := attempt + 1) > 2:
                    raise _ApiError(url, 0, f"{error}") from error
                await anyio.sleep(float(attempt))
                continue
            code = res.status_code
            if (code >= HTTPStatus.INTERNAL_SERVER_ERROR or code == HTTPStatus.TOO_MANY_REQUESTS or (code == HTTPStatus.FORBIDDEN and "retry-after" in res.headers)) and (attempt := attempt + 1) <= 2:
                raw_delay = res.headers.get("retry-after", "")
                delay = float(raw_delay) if raw_delay.replace(".", "", 1).isdigit() else -1.0
                await anyio.sleep(delay if 0.0 <= delay <= 60.0 else float(attempt))
                continue
            if not res.is_error:
                return res
            try:
                msg = msgspec.json.decode(_RAW_MAP.decode(res.content).get("message", b'""'), type=str).strip()
            except msgspec.DecodeError:
                msg = ""
            raise _ApiError(url, code, msg or res.text.strip()[:200] or res.reason_phrase)

    async def json[T](self, path: str, kind: TypeForm[T], /, *, params: Mapping[str, str | int] | None = None) -> T:
        return msgspec.json.decode((await self.request(path, params=params)).content, type=kind)

    async def paged[T](self, path: str, key: str, kind: TypeForm[tuple[T, ...]], /, *, params: Mapping[str, str | int] | None = None) -> tuple[T, ...]:
        items: list[T] = []
        url: str | None = path
        query: dict[str, str | int] | None = {**(params or {}), "per_page": 100}
        decoder = msgspec.json.Decoder(kind)
        while url is not None:
            res = await self.request(url, params=query)
            items.extend(decoder.decode(_RAW_MAP.decode(res.content)[key]))
            url, query = res.links.get("next", {}).get("url"), None
        return tuple(items)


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
        case str() if _QUOTED.search(value):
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


def _trace(archive: zipfile.ZipFile, job: _Job, ran: tuple[_Step, ...], members: Mapping[int, str] | None, whole: str, /) -> _Trace:
    first_num, failed_steps = ran[0].number, tuple(s for s in ran if s.conclusion in _FAILED)
    failed_nums = frozenset(s.number for s in failed_steps)
    texts: dict[int, list[str]] = {num: [] for num in failed_nums}
    events_by_step: defaultdict[int, list[_Event]] = defaultdict(list)
    image_lines: list[str] = []
    if members is not None:
        for number, member in members.items():
            raw_bytes = archive.read(member)
            has_cache = b"Cache " in raw_bytes
            if number != first_num and number not in failed_nums and not has_cache:
                continue
            text = raw_bytes.decode("utf-8", "replace")
            lines = _STAMP.sub("", _ANSI.sub("", text) if "\x1b" in text else text).splitlines()
            if number == first_num:
                image_lines = lines
            if number in failed_nums:
                texts[number] = lines
            if has_cache:
                events_by_step[number].extend(_Event(number, g, re.split(r"[,\s]", ln[hit.end() :], maxsplit=1)[0]) for ln in lines if (hit := _EVENT.match(ln)) and (g := hit.lastgroup) is not None)
    else:
        raw_bytes = archive.read(whole)
        has_cache, fmt, s1, s2 = b"Cache " in raw_bytes, "%Y-%m-%dT%H:%M:%S.%f", timedelta(seconds=1), timedelta(seconds=2)
        bounds = tuple((s.number, s.name, (s.started_at - s1).astimezone(UTC).strftime(fmt), ((s.completed_at or s.started_at) + s2).astimezone(UTC).strftime(fmt)) for s in ran if s.started_at)
        opened, depth, image_done = [bounds[0]], 0, False
        raw_text = raw_bytes.decode("utf-8", "replace")
        for line in (_ANSI.sub("", raw_text) if "\x1b" in raw_text else raw_text).splitlines():
            if image_done and not failed_nums and "##[" not in line and "Cache " not in line and not line.endswith("Post job cleanup."):
                continue
            stamp = _STAMP.match(line)
            ts = f"{stamp[1]}.{(stamp[2] or '').ljust(6, '0')[:6]}" if stamp else None
            content = line[stamp.end() :] if stamp else line
            depth += content.startswith("##[start-action") - content.startswith("##[end-action")
            if depth == 0 and (content.startswith("##[group]Run ") or content == "Post job cleanup."):
                name = content.removeprefix("##[group]")
                successor = min((b for b in bounds if b[0] > opened[-1][0]), key=lambda b: 2 if ts is not None and not b[2] <= ts < b[3] else int(b[1] != name), default=None)
                if successor is not None:
                    opened.append(successor)
            step_num = next((b[0] for b in reversed(opened) if ts is None or b[2] <= ts < b[3]), opened[-1][0])
            if step_num == first_num and not image_done:
                image_lines.append(content)
                image_done = content == "##[endgroup]" and "##[group]Runner Image" in image_lines
            if image_done and not failed_nums and not has_cache:
                break
            if step_num in failed_nums:
                texts[step_num].append(content)
            if has_cache and content.startswith("Cache ") and (hit := _EVENT.match(content)) and (g := hit.lastgroup) is not None:
                events_by_step[step_num].append(_Event(step_num, g, re.split(r"[,\s]", content[hit.end() :], maxsplit=1)[0]))
    facts = {name: val for line in takewhile(lambda ln: ln != "##[endgroup]", dropwhile(lambda ln: ln != "##[group]Runner Image", image_lines)) for name, sep, val in (line.partition(": "),) if sep}
    failures: list[_Failure] = []
    for step in failed_steps:
        lines = texts[step.number]
        opening = lines.index("##[endgroup]") + 1 if lines and lines[0].startswith("##[group]Run ") and "##[endgroup]" in lines else 0
        head = lines[opening : max((i for i, ln in enumerate(lines) if ln.startswith("##[error]")), default=len(lines) - 1) + 1]
        errors = tuple(ln.removeprefix("##[error]") for ln in head if ln.startswith("##[error]"))
        candidates = chain(
            (ln for ln in errors if not re.fullmatch(r"Process completed with exit code \d+\.", ln)),
            (ln for ln in head if re.match(r"\s*(?:FAIL(?:ED)?\b|ERROR\b|[Ee]rror(?:\[\w+\])?:|thread '.*' panicked)", ln)),
            (ln for ln in reversed(head) if ln.strip() and not ln.startswith("##[")),
            errors,
        )
        sig = re.sub(r"([(\[]) ", r"\1", " ".join(_VARYING.sub("#", next(candidates, "")).split()))[:120]
        failures.append(_Failure(step.number, sig, tuple(head[-60:]), len(head)))
    return _Trace(job.id, tuple(*events_by_step[number] for number in sorted(events_by_step)), tuple(failures), facts.get("Image"), facts.get("Version"))


def _logs(raw: bytes, jobs: Iterable[_Job], /) -> _Logs:
    named = {_KEYED.sub("", j.name): (j, ran) for j in jobs if (ran := tuple(s for s in j.steps if s.conclusion != "skipped" and s.started_at)) and j.created_at - j.started_at <= timedelta(seconds=5)}
    whole: dict[str, str] = {}
    steps: defaultdict[str, dict[int, str]] = defaultdict(dict)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        for member in archive.namelist():
            folder, slash, file = member.partition("/")
            if not slash:
                whole[_KEYED.sub("", folder.partition("_")[2].removesuffix(".txt"))] = member
            elif hit := re.match(r"\d+(?=_)", file):
                steps[_KEYED.sub("", folder)][int(hit[0])] = member
        found = whole.keys() | steps.keys()
        traces = tuple(_trace(archive, job, ran, steps.get(key), whole.get(key, "")) for key, (job, ran) in named.items() if key in found)
    return _Logs("read", traces, len(named.keys() - found), len(found - named.keys()))


# --- [CACHE]


def _write_atomic(target: Path, data: bytes, /) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=target.parent, prefix=f".{target.name}.")
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        Path(name).replace(target)
    except BaseException:
        Path(name).unlink(missing_ok=True)
        raise


def _partition_cached(directory: Path, runs: Sequence[_Run], logs: int, /) -> tuple[list[str], list[tuple[_Run, Path, bool, bytes | None]]]:
    hits: list[str] = []
    misses: list[tuple[_Run, Path, bool, bytes | None]] = []
    for index, run in enumerate(runs):
        wanted, path = index < logs, directory / f"{run.id}.json"
        try:
            raw: bytes | None = path.read_bytes()
            top = _RAW_MAP.decode(raw)
            same = msgspec.json.decode(_RAW_MAP.decode(top["run"]).get("run_attempt", b"1"), type=int) == run.run_attempt
            if same and (not wanted or msgspec.json.decode(top["logs"], type=str) in {"read", "expired"}):
                hits.append(f"{path}")
                continue
        except FileNotFoundError, KeyError, msgspec.DecodeError:
            raw, same = None, False
        misses.append((run, path, wanted, raw if same else None))
    return hits, misses


async def _tried[T](call: Awaitable[T], /) -> T | _ApiError:
    try:
        return await call
    except _ApiError as error:
        return error


async def _archived(gh: _GitHub, run: _Run, jobs: Iterable[_Job], attempt: int, /) -> _Logs:
    match await _tried(gh.request(f"repos/{run.repository.full_name}/actions/runs/{run.id}/attempts/{attempt}/logs")):
        case _ApiError(status=status):
            return _Logs("expired" if status in {HTTPStatus.NOT_FOUND, HTTPStatus.GONE} else "refused")
        case response:
            return _logs(response.content, jobs)


async def _fetch_record(gh: _GitHub, run: _Run, path: Path, /, *, wanted: bool, raw: bytes | None = None) -> str:
    try:
        kept = msgspec.json.decode(raw, type=_Record) if raw is not None else None
    except msgspec.DecodeError:
        kept = None
    url = f"repos/{run.repository.full_name}/actions/runs/{run.id}/jobs"
    jobs = kept.jobs if kept is not None else await gh.paged(url, "jobs", tuple[_Job, ...], params={"filter": "all"})
    opening = min((job.run_attempt for job in jobs), default=0)
    logs = await _archived(gh, run, (job for job in jobs if job.run_attempt == opening), opening) if wanted and jobs else _Logs("unread" if jobs else "read")
    traces = tuple(msgspec.structs.replace(t, failures=tuple(_Failure(f.step, f.signature) for f in t.failures)) for t in logs.traces)
    await anyio.to_thread.run_sync(_write_atomic, path, msgspec.json.encode(_Record(run=run, jobs=jobs, logs=logs.logs, traces=traces, missing=logs.missing, orphans=logs.orphans)))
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


async def _history(gh: _GitHub, repo: str, workflow: str, count: int, logs: int, filters: Mapping[str, str], /) -> Iterator[str]:
    info = await gh.json(f"repos/{repo}", dict[str, msgspec.Raw])
    full_name, branch, private = msgspec.json.decode(info["full_name"], type=str), msgspec.json.decode(info["default_branch"], type=str), msgspec.json.decode(info["private"], type=bool)
    base = f"repos/{full_name}/actions"

    async def listed() -> tuple[tuple[_Run, ...], int]:
        path = f"{base}/workflows/{quote(workflow, safe='')}/runs" if workflow else f"{base}/runs"

        async def page(n: int, /) -> tuple[tuple[_Run, ...], int]:
            body = await gh.json(path, dict[str, msgspec.Raw], params={"status": "completed", "per_page": 100, "page": n, **filters})
            return msgspec.json.decode(body["workflow_runs"], type=tuple[_Run, ...]), msgspec.json.decode(body["total_count"], type=int)

        first_runs, total = await page(1)
        later = await anyio.amap(lambda n: _tried(page(n)), range(2, (min(count, total, _LISTED) + 99) // 100 + 1))
        if refusal := next((h for h in later if isinstance(h, _ApiError)), None):
            raise refusal
        return (*first_runs, *(*entry[0] for entry in later if not isinstance(entry, _ApiError)))[:count], total

    found, caches, usage, limit = await anyio.gather(
        _tried(listed()),
        _tried(gh.paged(f"{base}/caches", "actions_caches", tuple[_Cache, ...])),
        _tried(gh.json(f"{base}/cache/usage", dict[str, msgspec.Raw])),
        _tried(gh.json(f"{base}/cache/storage-limit", dict[str, msgspec.Raw])),
    )
    if isinstance(found, _ApiError):
        raise found
    runs, total = found
    directory = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "github-actions" / full_name
    hits, misses = await anyio.to_thread.run_sync(_partition_cached, directory, runs, logs)
    fetched = await anyio.amap(lambda item: _tried(_fetch_record(gh, item[0], item[1], wanted=item[2], raw=item[3])), misses)

    def prune() -> None:
        for run_id in sorted(int(p.stem) for p in directory.glob("*.json") if p.stem.isdigit())[:-_LISTED]:
            (directory / f"{run_id}.json").unlink(missing_ok=True)

    await anyio.to_thread.run_sync(prune)
    refused = Counter(("runs", outcome.status) for outcome in fetched if isinstance(outcome, _ApiError))
    refused.update((noun, outcome.status) for noun, outcome in (("caches", caches), ("usage", usage), ("limit", limit)) if isinstance(outcome, _ApiError))
    gap = [{"gap": noun, "n": n, "cause": "refused", "status": status} for (noun, status), n in refused.items()]
    head = {"repo": full_name, "workflow": workflow, **filters, "n": len(runs), "total": f"{total}{'+' * (total >= _LISTED)}" if total > len(runs) else "", "gap": gap}
    files = [*hits, *(outcome for outcome in fetched if isinstance(outcome, str))]
    if not files:
        return _lines("runs", head)
    entries = () if isinstance(caches, _ApiError) else caches
    with duckdb.connect(config={"TimeZone": "UTC"}) as database:
        for name, value in (("failed", sorted(_FAILED)), ("private", private), ("ref", f"refs/heads/{branch}")):
            database.execute(f"SET VARIABLE {name} = $1", [value])
        cols = {f.name: _column(msgspec.inspect.type_info(f.type)) for f in msgspec.structs.fields(_Record)}
        database.execute("CREATE TABLE records AS SELECT * FROM read_json($files, columns = $columns)", {"files": files, "columns": cols})
        for name, query in _TABLES.items():
            database.sql(query).create(name)
        database.execute(f"CREATE TABLE caches AS SELECT unnest($1::{_column(msgspec.inspect.type_info(tuple[_Cache, ...]))}, max_depth := 2)", [msgspec.to_builtins(entries)])
        split = {key: re.findall(r"[^-_.:/@]+|[-_.:/@]+", key) for (key,) in database.execute("SELECT key FROM caches UNION SELECT key FROM events").fetchall()}
        shapes = dict.fromkeys(split, "")
        for position in range(max(map(len, split.values()), default=0)):
            values: defaultdict[str, set[str]] = defaultdict(set)
            for key, parts in split.items():
                values[shapes[key]].update(parts[position : position + 1])
            shapes = {key: shape + "".join("*" if len(values[shape]) > 1 and any(c.isdigit() for c in p) else p for p in split[key][position : position + 1]) for key, shape in shapes.items()}
        database.execute("CREATE TABLE shapes AS SELECT unnest($1::VARCHAR[]) AS key, unnest($2::VARCHAR[]) AS shape", [list(shapes), list(shapes.values())])
        (_, [window]), *sections, (label, stores) = ((k, [dict(zip(r.columns, row, strict=True)) for row in r.fetchall()]) for k, q in _SECTIONS.items() for r in (database.sql(q),))
    size = f"{msgspec.json.decode(usage['active_caches_size_in_bytes'], type=int) / 2**30:.1f}GiB" if isinstance(usage, dict) and "active_caches_size_in_bytes" in usage else ""
    cap = f"{msgspec.json.decode(limit['max_cache_size_gb'], type=int)}GB" if isinstance(limit, dict) and "max_cache_size_gb" in limit else ""
    return chain(_lines("runs", head), _lines("window:", window), *starmap(_section, sections), _section(label, stores, entries=len(entries), size=size, limit=cap))


# --- [DIAGNOSIS]


async def _diagnosis(gh: _GitHub, repo: str, run_id: str, attempt: str | None, /) -> Iterator[str]:
    base = f"repos/{repo}/actions/runs/{run_id}"
    run = await gh.json(f"{base}/attempts/{attempt}" if attempt is not None else base, _Run)
    jobs = await gh.paged(f"{base}/attempts/{run.run_attempt}/jobs", "jobs", tuple[_Job, ...])
    failed = tuple(job for job in jobs if job.conclusion in _FAILED)
    logs, notes = await anyio.gather(
        _archived(gh, run, jobs, run.run_attempt), anyio.amap(lambda job: _tried(gh.json(f"repos/{run.repository.full_name}/check-runs/{job.id}/annotations", tuple[dict[str, object], ...])), failed)
    )
    traces = {trace.job: trace for trace in logs.traces}
    blocks = {(j, f.step): tuple(_VARYING.sub("#", ln) for ln in f.lines) for j in failed for f in traces.get(j.id, _Trace(j.id)).failures if f.lines}
    repeats: defaultdict[tuple[str, ...], list[_Job]] = defaultdict(list)
    for (entry_job, _), blk in blocks.items():
        repeats[blk].append(entry_job)
    rows: list[dict[str, object]] = []
    for job, held in zip(failed, notes, strict=True):
        trace = traces.get(job.id, _Trace(job.id))
        captured = {f.step: f for f in trace.failures}
        steps = [
            {"number": s.number, "name": s.name, "result": s.conclusion, "signature": f.signature, "jobs": len(same) if len(same) > 1 else 0}
            | {"same": "" if own else same[0].name, "cut": f.length - len(f.lines) if own else 0, "log": [ln for ln in f.lines if own and ln.strip()]}
            for s in job.steps
            if s.conclusion in _FAILED
            for f in (captured.get(s.number, _Failure(s.number, "")),)
            for same in (repeats.get(blocks.get((job, f.step), ()), [job]),)
            for own in (same[0] is job,)
        ]
        ann = (
            [{"gap": "refused", "status": held.status}]
            if isinstance(held, _ApiError)
            else [{"place": f"{n.get('path', '')}:{n.get('start_line', 0)}", "level": n.get("annotation_level", ""), "message": f"{n.get('message', '')}".partition("\n")[0]} for n in held]
        )
        rows.append(
            {"name": job.name, "result": job.conclusion, "runner": ",".join(job.labels), "image": trace.image, "version": trace.version}
            | {"queue": job.started_at - job.created_at, "duration": (job.completed_at or job.started_at) - job.started_at, "step": steps, "annotation": ann}
        )
    ran = tuple(job for job in jobs if job.conclusion != "skipped")
    first = min((job.created_at for job in ran), default=run.run_started_at)
    last = max((job.completed_at or job.started_at for job in ran), default=first)
    gap = [{"gap": g, "n": n, "cause": c} for g, n, c in (("logs", 1, logs.logs), ("jobs", logs.missing, "nolog"), ("files", logs.orphans, "nojob")) if n and c != "read"]
    meta = {"id": run.id, "name": run.name, "result": run.conclusion, "attempt": run.run_attempt if run.run_attempt > 1 else 0, "event": run.event, "branch": run.head_branch}
    head = meta | {"commit": run.head_sha[:9], "title": run.display_title, "url": run.html_url, "pending": first - run.run_started_at, "wall": last - first, "gap": gap}
    step_names = {(job.id, step.number): step.name for job in jobs if job.id in traces for step in job.steps}
    caches = [{"job": j.name, "step": e.step, "name": step_names.get((j.id, e.step), ""), "outcome": e.outcome, "key": e.key} for j in jobs if j.id in traces for e in traces[j.id].events]
    return chain(_lines("run", head), _lines("jobs:", {"n": f"{len(jobs)}", **Counter(f"{job.conclusion}" for job in jobs)}), _section("failed", rows), _section("caches", caches))


# --- [COMPOSITION] ----------------------------------------------------------------------


async def _resolve_repo() -> tuple[str, str]:
    if gh_repo := os.environ.get("GH_REPO", "").strip():
        match gh_repo.strip("/").split("/"):
            case [host, owner, name]:
                return f"{owner}/{name}", host
            case [owner, name]:
                return f"{owner}/{name}", ""
            case _:
                raise _ApiError("GH_REPO", 0, f"invalid GH_REPO: {gh_repo}")
    try:
        override, remote = await anyio.gather(
            anyio.run_process(("git", "config", "--get-regexp", r"^remote\..*\.gh-resolved$"), check=False), anyio.run_process(("git", "remote", "get-url", "origin"), check=False)
        )
    except* OSError:
        override = remote = None
    if override and remote and override.returncode != 0 and remote.returncode == 0:
        hit = re.fullmatch(r"(?:(?:https?|ssh)://(?:[^@]+@)?|git@)(?P<host>[^/:]+)[:/](?P<repo>[\w.-]+/[\w.-]+?)(?:\.git)?/?", remote.stdout.decode("utf-8", "replace").strip())
        if hit and hit["host"].casefold() in {"github.com", os.environ.get("GH_HOST", "").strip().casefold()}:
            return hit["repo"], hit["host"]
    cmd = ("gh", "repo", "view", "--json", "nameWithOwner,url")
    try:
        view = msgspec.json.decode(await _run_cmd(*cmd), type=dict[str, str])
        return view["nameWithOwner"], urlparse(view.get("url", "")).hostname or ""
    except (KeyError, msgspec.DecodeError) as error:
        raise _ApiError(" ".join(cmd), 0, f"{error}") from error


def main(argv: Sequence[str] | None = None, /) -> int:
    """Reports GitHub Actions run history or one run's failures."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", nargs="?", default="", help="Repository as owner/name, run id, run URL, or attempt URL, else the working folder's repository.")
    parser.add_argument("--workflow", default="", help="Workflow file name or id.")
    parser.add_argument("--runs", type=int, default=100, help="Newest completed runs.")
    parser.add_argument("--logs", type=int, default=50, help="Newest runs among them with log archives read.")
    parser.add_argument("--branch", default="", help="Branch of the runs.")
    parser.add_argument("--event", default="", help="Triggering event of the runs.")
    args = parser.parse_args(argv)
    for flag, val, lo in (("--runs", args.runs, 1), ("--logs", args.logs, 0)):
        if not lo <= val <= _LISTED:
            parser.error(f"{flag} must be between {lo} and {_LISTED}")

    async def run() -> Iterator[str]:
        hit = re.fullmatch(r"(?:https://(?P<host>[^/]+)/(?P<repo>[\w.-]+/[\w.-]+)/actions/runs/)?(?P<run>\d+)(?:/attempts/(?P<attempt>\d+))?(?:/.*)?", args.target)
        repo, host = (hit["repo"], hit["host"] or "") if hit and hit["repo"] else (args.target, "") if not hit and args.target not in {"", "{owner}/{repo}"} else await _resolve_repo()
        async with _GitHub(host) as gh:
            if hit:
                return await _diagnosis(gh, repo, hit["run"], hit["attempt"])
            return await _history(gh, repo, args.workflow, args.runs, args.logs, {k: v for k, v in (("branch", args.branch), ("event", args.event)) if v})

    try:
        lines = anyio.run(run)
    except _ApiError as error:
        sys.stdout.writelines(f"{line}\n" for line in _lines("failed", {"call": error.call, "status": error.status, "reason": error.reason}))
        return error.returncode
    sys.stdout.writelines(f"{line}\n" for line in lines)
    return 0


if __name__ == "__main__":
    sys.exit(main())
