"""Families of a declared set built, aligned, checked, approved and published across worker processes, a font again only when what it is made from changed."""

from datetime import timedelta
from functools import cache
from pathlib import Path
import sys
from typing import Literal, override, Self
lazy from collections import Counter
lazy from collections.abc import Iterable
lazy import copy
lazy from functools import partial
lazy from importlib import metadata, resources
lazy from inspect import getfile
lazy from itertools import starmap
lazy import time

import msgspec
lazy from anyio import amap, to_process, to_thread
lazy from expression import Error, Ok
lazy from expression.extra.result import catch
lazy from fontTools.ufoLib.errors import UFOLibError
lazy from packaging.markers import prepare_environment
lazy from packaging.requirements import Requirement
lazy from packaging.utils import canonicalize_name
lazy import ufoLib2

from rasm.foundry.declaration import Faces, FontSet
from rasm.records.hashes import ContentHash
from rasm.typography.checks import Finding
from rasm.typography.corpora import Corpus
from rasm.typography.metrics import VerticalMetrics
lazy from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
lazy from rasm.records.files import atomic_write, read_bytes, RecordFile
lazy from rasm.records.hashes import content_hash, file_hash
lazy from rasm.records.iterables import reachable
lazy from rasm.typography import approvals, checks, fontspector
lazy from rasm.typography.approvals import ShapingTests
lazy from rasm.typography.builds import Build, built
lazy from rasm.typography.checks import Check, checked
lazy from rasm.typography.compiled import CompiledFont

# --- [TYPES] ----------------------------------------------------------------------------


class Report(msgspec.Struct, frozen=True, kw_only=True):
    """What a command did for one face, with the hash of its font."""

    face: str
    state: Literal["built", "current", "checked", "approved", "published"]
    duration: timedelta
    hash: ContentHash

    @override
    def __str__(self) -> str:
        """Returns the report as a line for a person."""
        return f"{self.face} {self.state} in {self.duration.total_seconds():.1f} s" if self.state == "built" else f"{self.face} {self.state}"


class _Stamp(msgspec.Struct, frozen=True, array_like=True):
    """Record beside a font: the hash of what made it, its own hash, the metrics its drawing asks for, and the ones it holds."""

    inputs: ContentHash
    font: ContentHash
    own: VerticalMetrics
    metrics: VerticalMetrics


class Built(msgspec.Struct, frozen=True, kw_only=True):
    """Font of one face as it is stored, with whether this run built it and how long that took."""

    face: Faces
    stamp: _Stamp
    state: Literal["built", "current"] = "current"
    duration: timedelta = timedelta()

    def reported(self, state: Literal["checked", "approved", "published"] | None = None, /) -> Report:
        """Returns the report of a face a command brought to a state."""
        return Report(face=self.face.postscript, state=state or self.state, duration=self.duration, hash=self.stamp.font)


class _Verdict(msgspec.Struct, frozen=True, kw_only=True):
    """Findings of one font with the hash of everything they were measured on."""

    identity: ContentHash
    findings: tuple[Finding, ...]


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Font set opened for one command: its folders, the selected faces, and the hashes of the code its fonts and findings come from, plain values each worker process receives whole."""

    fonts: FontSet
    root: Path
    output: Path
    selected: frozenset[str]
    corpus: Corpus | None
    making: ContentHash
    judging: ContentHash

    @classmethod
    def opened(cls, declaration: Path, names: tuple[str, ...], /, *, output: Path) -> Outcome[Self]:
        """Reads a set and its texts, selects faces by name, and hashes the installed code that makes and checks its fonts.

        Args:
            declaration: File declaring the set.
            names: Families or faces, none for the whole set.
            output: Folder the set's sources, fonts and reports write to.

        Returns:
            Ok(project), or the faults of the declaration, the texts, the names and the installed files together.
        """
        program, library = (name.rpartition(".")[0] for name in (__name__, built.__module__))
        judges = {Path(getfile(module)) for module in (approvals, checks, fontspector)}

        def held(fonts: FontSet, /) -> Outcome[Self]:
            texts: Outcome[Corpus | None] = Ok(None) if fonts.corpus is None else RecordFile(path=declaration.parent / fonts.corpus, decoder=msgspec.json.Decoder(Corpus)).read()
            return combined(texts, fonts.selected(*names), _sources(library), _sources(program)).map(
                lambda corpus, faces, drawing, running: cls(
                    fonts=fonts,
                    root=declaration.parent,
                    output=output,
                    selected=frozenset(face.postscript for face in faces),
                    corpus=corpus,
                    making=content_hash(_Stamp, corpus, _versions(program), sys.version_info, running, tuple(held for path, held in drawing if path not in judges)),
                    judging=content_hash(_Verdict, tuple(held for path, held in drawing if path in judges), fontspector.version().default_value("")),
                )
            )

        return RecordFile(path=declaration, decoder=msgspec.json.Decoder(FontSet)).read().bind(held)

    @property
    def families(self) -> tuple[tuple[Faces, ...], ...]:
        """Every family holding a selected face, whole, as its fonts share one line height."""
        names = dict.fromkeys(face.typographic for face in self.fonts.faces if face.postscript in self.selected)
        return tuple(tuple(face for face in self.fonts.faces if face.typographic == name) for name in names)

    # --- [FILES]

    def _original(self, face: Faces, /) -> Path:
        return self.root / next(group.original for group in self.fonts.groups if group.name == face.family) / face.original

    def _ufo(self, face: Faces, /) -> Path:
        return self.output / "source" / f"{face.postscript}.ufo"

    def _font(self, face: Faces, /) -> Path:
        return self.output / face.typographic.replace(" ", "") / f"{face.postscript}.ttf"

    def _stamp(self, face: Faces, /) -> RecordFile[_Stamp]:
        return RecordFile(path=self._font(face).with_suffix(".json"), decoder=msgspec.json.Decoder(_Stamp))

    def _verdict(self, face: Faces, /) -> RecordFile[_Verdict]:
        return RecordFile(path=self.output / "check" / f"{face.postscript}.json", decoder=msgspec.json.Decoder(_Verdict))

    def _approval(self, face: Faces, /) -> RecordFile[ShapingTests]:
        return RecordFile(path=self.root / self.fonts.approvals / f"{face.postscript}.json", decoder=msgspec.json.Decoder(ShapingTests), encoder=lambda tests: tests.encoded)

    # --- [BUILDING]

    async def build(self, family: tuple[Faces, ...], /) -> Outcome[tuple[Built, ...]]:
        """Builds the faces of a family whose inputs changed, each in a worker process, then sets its fonts to one line height."""
        return await accumulated(await amap(partial(to_process.run_sync, self._made), family)).abind(partial(to_process.run_sync, self._aligned))

    def _made(self, face: Faces, /) -> Outcome[Built]:
        """Keeps a font whose record names today's inputs and the stored bytes, else builds it."""
        started = time.monotonic()

        def current(original: CompiledFont, /) -> Outcome[Built]:
            inputs = content_hash(_Stamp, self.making, original.data, face)
            match combined(self._stamp(face).read(), read_bytes(self._font(face))).outcome:
                case Ok((stamp, data)) if (stamp.inputs, stamp.font) == (inputs, content_hash(Built, data)):
                    return Ok(Built(face=face, stamp=stamp))
                case _:
                    return built(original, face, corpus=self.corpus).bind(lambda done: self._written(face, done, inputs, done.font.metrics))

        return CompiledFont.read(self._original(face)).bind(current).map(lambda done: copy.replace(done, duration=timedelta(seconds=time.monotonic() - started)))

    def _written(self, face: Faces, done: Build, inputs: ContentHash, own: VerticalMetrics, /) -> Outcome[Built]:
        """Writes a build's UFO, then its font, then the record that makes them current."""
        path, stamp = self._ufo(face), _Stamp(inputs, content_hash(Built, done.font.data), own, done.font.metrics)
        return (
            atomic_write(path, lambda stage: catch(done.ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
            .bind(lambda _: atomic_write(self._font(face), done.font.data))
            .bind(lambda _: self._stamp(face).write(stamp))
            .map(lambda _: Built(face=face, stamp=stamp, state="built"))
        )

    def _aligned(self, family: tuple[Built, ...], /) -> Outcome[tuple[Built, ...]]:
        """Rewrites each font of a family that holds another line than the family shares."""
        shared = tuple(done.stamp.own for done in family)
        return accumulated(Ok(done) if done.stamp.metrics == metrics else self._remetered(done, metrics) for done in family for metrics in (done.stamp.own.aligned(shared),))

    def _remetered(self, done: Built, metrics: VerticalMetrics, /) -> Outcome[Built]:
        ufo = self._ufo(done.face)
        return (
            combined(catch(ufoLib2.Font.open, exception=UFOLibError)(ufo, lazy=False).map_error(partial(Fault.of, Reason.UNREADABLE, ufo)), CompiledFont.read(self._font(done.face)))
            .map(lambda source, font: Build(ufo=source, font=font).remetered(metrics))
            .bind(lambda moved: self._written(done.face, moved, done.stamp.inputs, done.stamp.own))
            .map(lambda moved: copy.replace(done, stamp=moved.stamp))
        )

    # --- [CHECKING]

    async def check(self, family: tuple[Faces, ...], /) -> Outcome[tuple[Built, ...]]:
        """Builds a family and measures the selected fonts whose findings are not already recorded, after one Fontspector run over the family."""
        return await (await self.build(family)).abind(self._judged)

    async def _judged(self, family: tuple[Built, ...], /) -> Outcome[tuple[Built, ...]]:
        judged = tuple(done for done in family if done.face.postscript in self.selected)
        context = tuple(done.stamp.font for done in family)

        def known(done: Built, approved: ShapingTests | None, /) -> tuple[Built, ShapingTests | None, _Verdict | None, ContentHash]:
            identity = content_hash(_Verdict, self.judging, done.stamp.inputs, done.stamp.font, context, approved)
            return done, approved, self._verdict(done.face).read().to_option().filter(lambda verdict: verdict.identity == identity).to_optional(), identity

        async def judged_all(approved: tuple[ShapingTests | None, ...], /) -> Outcome[tuple[Built, ...]]:
            rows = tuple(map(known, judged, approved, strict=True))
            files = {self._font(done.face): done.face for done in family}
            profile = Ok(frozendict[Path, tuple[Finding, ...]]()) if all(verdict for _, _, verdict, _ in rows) else await to_thread.run_sync(fontspector.inspected, files)

            async def verdict(row: tuple[Built, ShapingTests | None, _Verdict | None, ContentHash], /) -> Outcome[Built]:
                done, tests, held, identity = row
                found = Ok(held) if held is not None else await profile.abind(lambda findings: to_process.run_sync(self._measured, done, tests, identity, findings[self._font(done.face)]))
                return found.bind(partial(self._met, done))

            return accumulated(await amap(verdict, rows))

        return await accumulated(self._approval(done.face).found().map(lambda found: found.to_optional()) for done in judged).abind(judged_all)

    def _measured(self, done: Built, approved: ShapingTests | None, identity: ContentHash, external: tuple[Finding, ...], /) -> Outcome[_Verdict]:
        """Runs the library's checks on a stored font and records every finding, a missing approval of shaping one of them."""
        unapproved = Finding(check=Check.SHAPING, subject=self._approval(done.face).path.name, measured="absent", bound="approved")
        return (
            combined(CompiledFont.read(self._font(done.face)), CompiledFont.read(self._original(done.face)))
            .bind(lambda font, original: checked(font, done.face, original=original, corpus=self.corpus, approved=approved))
            .map(lambda found: _Verdict(identity=identity, findings=(*external, *((unapproved,) if approved is None and Check.SHAPING in Check.of(done.face) else ()), *found)))
            .bind(lambda verdict: self._verdict(done.face).write(verdict).map(lambda _: verdict))
        )

    def _met(self, done: Built, verdict: _Verdict, /) -> Outcome[Built]:
        """Returns the font, or `UNMET` with the checks it misses and the report holding each finding."""
        counts = Counter(finding.check for finding in verdict.findings)
        missed = ", ".join(f"{count} {check}" for check, count in counts.items())
        return Error(Fault.of(Reason.UNMET, done.face.postscript, self._verdict(done.face).path, member=missed)) if counts else Ok(done)

    # --- [RELEASING]

    async def approve(self, family: tuple[Faces, ...], /) -> Outcome[tuple[Built, ...]]:
        """Builds a family and records the shaping of its selected text faces as approved."""
        return (await self.build(family)).bind(
            lambda builds: accumulated(
                CompiledFont.read(self._font(done.face)).bind(lambda font: self._approval(done.face).write(ShapingTests.of(font, self.corpus or done.face.coverage.corpus))).map(lambda _: done)
                for done in builds
                if done.face.postscript in self.selected and Check.SHAPING in Check.of(done.face)
            )
        )

    def publish(self, destination: Path, done: Built, /) -> Outcome[Built]:
        """Writes a checked font into a folder as TrueType and WOFF2."""
        path = destination / self._font(done.face).name
        return CompiledFont.read(self._font(done.face)).bind(lambda font: accumulated(starmap(atomic_write, ((path, font.data), (path.with_suffix(".woff2"), font.woff2))))).map(lambda _: done)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _sources(package: str, /) -> Outcome[tuple[tuple[Path, ContentHash], ...]]:
    """Files of an installed package with their hashes, compiled bytecode left out."""
    with resources.as_file(resources.files(package)) as root:
        return accumulated(file_hash(path).map(lambda held: (path, held)) for path in sorted(root.rglob("*")) if path.is_file() and "__pycache__" not in path.parts)


@cache
def _installed(name: str, /) -> tuple[str, tuple[Requirement, ...]]:
    distribution = metadata.distribution(name)
    return distribution.version, tuple(map(Requirement, distribution.requires or ()))


def _versions(package: str, /) -> frozendict[str, str]:
    """Installed version of every distribution a package depends on, the extras asked for included."""
    start: tuple[str, frozenset[str]] = canonicalize_name(package), frozenset()

    def required(held: tuple[str, frozenset[str]], /) -> Iterable[tuple[str, frozenset[str]]]:
        name, extras = held
        environment = prepare_environment({"extra": extras})
        return (
            (canonicalize_name(requirement.name), frozenset(requirement.extras))
            for requirement in _installed(name)[1]
            if requirement.marker is None or requirement.marker.evaluate_prepared(environment)
        )

    return frozendict({name: _installed(name)[0] for name, _ in reachable((start,), required)})
