"""Cases divided among Blenders and reported in one session, a new Blender taking over those that one left as it crashed."""

from collections import deque
from collections.abc import Iterable, Iterator, Mapping, Sequence
from contextlib import ExitStack
from dataclasses import dataclass, field
from io import BufferedReader
from itertools import count
import os
from pathlib import Path
import re
import signal
from subprocess import Popen
from tempfile import TemporaryDirectory
from time import monotonic
from typing import Literal

import msgspec
import pytest

from rasm.blender_host.plugin import FAULTS, takes
from rasm.blender_host.runner import case_folders, collect, ended_within, Ending, Host, open_display
from rasm.blender_host.worker import CASES, Finished, JOURNAL, LOG, Started

# --- [VALUES] ---------------------------------------------------------------------------

_PYTEST_FRAME = re.compile(r'^ +File ".*[/\\](?:_pytest|pluggy)[/\\].*\n?', re.MULTILINE)

# --- [TYPES] ----------------------------------------------------------------------------


class _Share(msgspec.Struct, frozen=True, kw_only=True):
    """Cases one Blender runs, or the one case whose crash it repeats to save the scene behind it."""

    windowed: bool
    cases: tuple[str, ...]
    crash: str | None = None


_event = msgspec.json.Decoder(Started | Finished).decode


@dataclass(slots=True, kw_only=True)
class _Worker:
    """Blender running a share, and how far it came."""

    share: _Share
    scope: ExitStack
    profile: Path
    folder: Path
    process: Popen[bytes]
    journal: BufferedReader
    started: Started | None = None
    finished: set[str] = field(default_factory=set)
    failures: list[str] = field(default_factory=list)

    def events(self) -> Iterator[Started | Finished]:
        """Read each whole line the Blender wrote since the last call."""
        while (line := self.journal.readline()).endswith(b"\n"):
            yield _event(line)
        self.journal.seek(-len(line), os.SEEK_CUR)

    def printed(self, start: int = 0, /) -> str:
        """Return what the Blender wrote to its log from a byte on."""
        return _PYTEST_FRAME.sub("", (self.folder / LOG).read_bytes()[start:].decode("utf-8", errors="replace")).strip()


@dataclass(slots=True, kw_only=True)
class _Run:
    """Shares waiting for a Blender, those that have one, and the session their reports go to."""

    session: pytest.Session
    items: Mapping[str, pytest.Item]
    host: Host
    scope: ExitStack
    pending: deque[_Share]
    workers: list[_Worker] = field(default_factory=list)
    numbers: Iterator[int] = field(default_factory=lambda: count(1))
    display: Mapping[str, str] | None = None

    def complete(self) -> None:
        """Run every share, as many at once as the run has Blenders."""
        deadline = None if self.host.timeout is None else monotonic() + self.host.timeout
        while self.pending or self.workers:
            while self.pending and len(self.workers) < self.host.sessions:
                self._begin(self.pending.popleft())
            for worker in tuple(self.workers):
                status = ended_within(worker.process, 0.02)
                for event in worker.events():
                    self._record(worker, event)
                self._stop_early()
                if status is not None:
                    self.workers.remove(worker)
                    self._end(worker, status)
                    worker.scope.close()
            if deadline is not None and monotonic() > deadline:
                running = ", ".join(worker.started.nodeid for worker in self.workers if worker.started is not None)
                raise self.session.Interrupted(f"the run reached its {self.host.timeout} s, in {running or 'no case'}")
        self._stop_early()

    def _stop_early(self) -> None:
        """Stop where a report met a limit on failures, as pytest does between two cases."""
        if self.session.shouldfail:
            raise self.session.Failed(self.session.shouldfail)
        if self.session.shouldstop:
            raise self.session.Interrupted(self.session.shouldstop)

    # --- [BLENDERS]

    def _begin(self, share: _Share, /) -> None:
        """Start a Blender on a share, or fail its cases with the reason none starts."""
        config, scope = self.session.config, ExitStack()
        self.scope.callback(scope.close)
        profile = Path(scope.enter_context(TemporaryDirectory(ignore_cleanup_errors=True)))
        folder = config.getoption("--blender-artifacts") / "workers" / str(next(self.numbers))
        folder.mkdir(parents=True)
        (profile / CASES).write_bytes(msgspec.json.encode(share.cases))
        (profile / JOURNAL).touch()
        seed = getattr(config.option, "randomly_seed", None)
        package = __name__.rpartition(".")[0]
        arguments = (
            *(("-p", f"{package}.windows") if share.windowed else ()),
            *("-p", f"{package}.worker", f"--blender-worker={profile}", "--capture=no"),
            *(() if share.crash is None else (f"--blender-scene={folder / 'crashed.blend'}",)),
            *case_folders(profile, folder),
            *self.host.arguments,
            *(() if seed is None else (f"--randomly-seed={seed}",)),
        )
        try:
            if share.windowed and self.display is None:
                self.display = open_display(self.scope)
            process = self.host.start(scope, profile, folder, arguments, log=folder / LOG, windowed=share.windowed, leads=False, display=self.display or {} if share.windowed else {})
        except OSError as refusal:
            self._fail(share.cases, str(refusal), "setup")
        else:
            self.workers.append(_Worker(share=share, scope=scope, profile=profile, folder=folder, process=process, journal=scope.enter_context((profile / JOURNAL).open("rb"))))

    def _end(self, worker: _Worker, status: int, /) -> None:
        """Report what a Blender that ended left unsaid, and give the cases it never came to to the next."""
        share, left = worker.share, tuple(case for case in worker.share.cases if case not in worker.finished)
        native, errors = collect(worker.profile, worker.folder)
        stack = _PYTEST_FRAME.sub("", native).strip()
        crashed = status < 0 or status > 255
        cause = f"Blender ended on {signal.Signals(-status).name if status < 0 else f'status {status}'}"
        following = _Share(windowed=share.windowed, cases=left)
        match worker.started, left:
            case _ if share.crash is not None:
                scene = worker.folder / "crashed.blend"
                found = f"Scene before the line that ended it: {scene}" if scene.exists() else "The case saved no scene when run again alone"
                self._fail(share.cases, "\n\n".join((share.crash, *(("Run again alone, the case ended well",) if worker.finished else ()), found)), "call")
                return
            case None, (first, *others) if not worker.finished:
                self._fail((first,), f"{cause} before a case could start\n\n{stack or worker.printed()}", "setup")
                self._fail(others, f"{cause} before a case could start, as {first} shows", "setup")
            case _, (_, *_) if (worker.folder / "session-exit.json").exists():
                ending = msgspec.json.decode((worker.folder / "session-exit.json").read_bytes(), type=Ending)
                raise self.session.Interrupted(f"pytest ended on {ending.exit_code} with {len(left)} cases left in {worker.folder}")
            case Started(nodeid, start), _:
                text = "\n\n".join(filter(None, (f"{cause} in this case", stack, worker.printed(start))))
                following = _Share(windowed=share.windowed, cases=tuple(case for case in left if case != nodeid))
                if crashed:
                    self.pending.append(_Share(windowed=share.windowed, cases=(nodeid,), crash=text))
                else:
                    self._fail((nodeid,), text, "call")
                self._requeue(following)
            case _:
                if crashed or left:
                    self._fault("\n\n".join(filter(None, (f"{cause} after its last case, with {worker.folder}", stack))))
                self._requeue(following)
        for error in errors:
            if not any(error in failure for failure in worker.failures):
                self._fault(error)

    def _requeue(self, share: _Share, /) -> None:
        if share.cases:
            self.pending.appendleft(share)

    # --- [REPORTS]

    def _record(self, worker: _Worker, event: Started | Finished, /) -> None:
        """Follow a worker's journal, and log the reports of each case that ended."""
        match event:
            case Started():
                worker.started = event
            case Finished(nodeid, reports):
                worker.started = None
                worker.finished.add(nodeid)
                if worker.share.crash is None:
                    config = self.session.config
                    decoded = tuple(config.hook.pytest_report_from_serializable(config=config, data=report) for report in reports)
                    worker.failures.extend(report.longreprtext for report in decoded if report.failed)
                    self._log(nodeid, decoded)

    def _fail(self, cases: Iterable[str], text: str, phase: Literal["setup", "call"], /) -> None:
        """Log cases that wrote no report of their own as failed."""
        for nodeid in cases:
            location, names = self.items[nodeid].location, dict[str, Literal[1]].fromkeys(self.items[nodeid].keywords, 1)
            self._log(nodeid, (pytest.TestReport(nodeid, location, names, "failed", text, phase), pytest.TestReport(nodeid, location, names, "passed", None, "teardown")))

    def _log(self, nodeid: str, reports: Sequence[pytest.TestReport], /) -> None:
        """Give pytest a case's reports in one piece, as those of Blenders running at once would mix."""
        item = self.items[nodeid]
        item.ihook.pytest_runtest_logstart(nodeid=nodeid, location=item.location)
        for report in reports:
            item.ihook.pytest_runtest_logreport(report=report)
        item.ihook.pytest_runtest_logfinish(nodeid=nodeid, location=item.location)

    def _fault(self, text: str, /) -> None:
        """Keep a failure no case holds for the launcher."""
        stash = self.session.config.stash
        stash[FAULTS] = (*stash.get(FAULTS, ()), text)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _divided(items: Sequence[pytest.Item], blenders: int, /) -> Iterator[_Share]:
    """Divide whole files among Blenders, the longest first and each to the Blender with the fewest cases, those that take a window apart."""
    for windowed in (False, True):
        chosen = tuple(item for item in items if ("window" in takes(item)) is windowed)
        files = (tuple(item.nodeid for item in chosen if item.path == path) for path in dict.fromkeys(item.path for item in chosen))
        shares: tuple[list[str], ...] = tuple([] for _ in range(blenders))
        for cases in sorted(files, key=len, reverse=True):
            min(shares, key=len).extend(cases)
        yield from (_Share(windowed=windowed, cases=tuple(share)) for share in shares if share)


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser) -> None:
    """Take what the launcher starts Blenders from."""
    parser.getgroup("blender").addoption("--blender-host", type=msgspec.json.Decoder(Host).decode, required=True, help="What the Blenders running cases start from, as JSON.")


@pytest.hookimpl(tryfirst=True)
def pytest_runtestloop(session: pytest.Session) -> bool | None:
    """Run the collected cases in Blenders of their own, leaving a session that runs none to pytest."""
    if session.config.option.collectonly or (session.testsfailed and not session.config.option.continue_on_collection_errors):
        return None
    host = session.config.getoption("--blender-host")
    with ExitStack() as scope:
        _Run(session=session, items={item.nodeid: item for item in session.items}, host=host, scope=scope, pending=deque(_divided(session.items, host.sessions))).complete()
    return True


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
