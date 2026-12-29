"""Families of a declared set built, aligned, checked, approved and published across worker processes, a font again only when what it is made from changed."""

from datetime import timedelta
from functools import cache
from pathlib import Path
import sys
from typing import Literal, override, Self
lazy from collections.abc import Iterable
lazy import copy
lazy from functools import partial
lazy from importlib import metadata, resources
lazy from inspect import getfile
lazy from itertools import starmap
lazy import shutil
lazy import time

import msgspec
lazy from anyio import amap, to_process
lazy from expression import Error, Ok
lazy from expression.extra.result import catch
lazy from fontTools.ufoLib.errors import UFOLibError
lazy from packaging.markers import prepare_environment
lazy from packaging.requirements import Requirement
lazy from packaging.utils import canonicalize_name
lazy import ufoLib2

from rasm.fonts.checks import Finding
from rasm.fonts.opentype import VerticalMetrics
from rasm.foundry.declaration import Faces
from rasm.records.hashes import ContentHash
lazy from rasm.fonts.builds import Build
lazy from rasm.fonts.checks import checked, ShapingTests
lazy from rasm.fonts.corpora import Corpus
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.opentype import OpenTypeFont
lazy from rasm.foundry.declaration import FontSet
lazy from rasm.records.faults import accumulated, combined, Fault, keyed, Outcome, Reason
lazy from rasm.records.files import atomic_write, read_with, RecordFile
lazy from rasm.records.hashes import content_hash, file_hash
lazy from rasm.records.iterables import grouped, reachable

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
    """Font set opened for one command: its faces with their texts, the selected ones, its folders, and the hashes of the code its fonts and findings come from, plain values each worker process receives whole."""

    faces: tuple[Faces, ...]
    selected: frozenset[str]
    root: Path
    approvals: Path
    output: Path
    making: ContentHash
    judging: ContentHash

    @classmethod
    def opened(cls, declaration: Path, names: tuple[str, ...], /, *, output: Path) -> Outcome[Self]:
        """Reads a set and its texts, selects faces by name, and hashes the installed code that makes and checks its fonts.

        Args:
            declaration: File declaring the set.
            names: Families or faces, none for the whole set.
            output: Folder the set's sources, fonts and findings write to.

        Returns:
            Ok(project), or the faults of the declaration, the texts, the names and the installed files together.
        """
        program, library = (name.rpartition(".")[0] for name in (__name__, Build.__module__))
        checks = Path(getfile(checked)).name
        fontspector = shutil.which("fontspector")
        inspecting: Outcome[ContentHash] = Ok(b"") if fontspector is None else file_hash(Path(fontspector))

        def held(fonts: FontSet, /) -> Outcome[Self]:
            texts: Outcome[Corpus | None] = Ok(None) if fonts.corpus is None else RecordFile(path=declaration.parent / fonts.corpus, decoder=msgspec.json.Decoder(Corpus)).read()
            return combined(texts, fonts.selected(*names), _sources(library), _sources(program), inspecting).map(
                lambda corpus, selected, drawing, running, inspector: cls(
                    faces=tuple(msgspec.structs.replace(face, coverage=copy.replace(face.coverage, texts=corpus)) for face in fonts.faces),
                    selected=selected,
                    root=declaration.parent,
                    approvals=declaration.parent / fonts.approvals,
                    output=output,
                    making=content_hash(_Stamp, _versions(program), sys.version_info, running, {name: digest for name, digest in drawing.items() if name != checks}),
                    judging=content_hash(_Verdict, drawing[checks], inspector),
                )
            )

        return RecordFile(path=declaration, decoder=msgspec.json.Decoder(FontSet)).read().bind(held)

    @property
    def families(self) -> tuple[tuple[Faces, ...], ...]:
        """Every family holding a selected face, whole, as its fonts share one line height."""
        names = dict.fromkeys(face.typographic for face in self.faces if face.postscript in self.selected)
        families = grouped((face.typographic, face) for face in self.faces)
        return tuple(map(families.__getitem__, names))

    # --- [FILES]

    def _ufo(self, face: Faces, /) -> Path:
        return self.output / "source" / f"{face.postscript}.ufo"

    def _font(self, face: Faces, /) -> Path:
        return self.output / face.typographic.replace(" ", "") / f"{face.postscript}.ttf"

    def _stamp(self, face: Faces, /) -> RecordFile[_Stamp]:
        return RecordFile(path=self._font(face).with_suffix(".json"), decoder=msgspec.json.Decoder(_Stamp))

    def _approval(self, face: Faces, /) -> RecordFile[ShapingTests]:
        return RecordFile(path=self.approvals / f"{face.postscript}.json", decoder=msgspec.json.Decoder(ShapingTests), encoder=lambda tests: tests.encoded)

    # --- [BUILDING]

    async def build(self, family: tuple[Faces, ...], /) -> Outcome[tuple[Built, ...]]:
        """Builds the faces of a family whose inputs changed, each in a worker process, then sets its fonts to one line height."""
        return await accumulated(await amap(partial(to_process.run_sync, self._made), family)).abind(partial(to_process.run_sync, self._aligned))

    def _made(self, face: Faces, /) -> Outcome[Built]:
        """Keeps a font whose record names today's inputs and the stored bytes, else builds it."""
        started = time.monotonic()

        def current(original: OpenTypeFont, /) -> Outcome[Built]:
            inputs = content_hash(_Stamp, self.making, original.data, face)
            match combined(self._stamp(face).read(), read_with(Path.read_bytes, self._font(face))).outcome:
                case Ok((stamp, data)) if (stamp.inputs, stamp.font) == (inputs, content_hash(Built, data)):
                    return Ok(Built(face=face, stamp=stamp))
                case _:
                    return Build.from_font(original, face).bind(lambda done: self._written(face, done, inputs, done.font.metrics))

        return OpenTypeFont.read(self.root / face.original).bind(current).map(lambda done: copy.replace(done, duration=timedelta(seconds=time.monotonic() - started)))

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
        return accumulated(Ok(done) if done.stamp.metrics == metrics else self._realigned(done, metrics) for done in family for metrics in (done.stamp.own.aligned(shared),))

    def _realigned(self, done: Built, metrics: VerticalMetrics, /) -> Outcome[Built]:
        ufo = self._ufo(done.face)
        return (
            combined(catch(ufoLib2.Font.open, exception=UFOLibError)(ufo, lazy=False).map_error(partial(Fault.of, Reason.UNREADABLE, ufo)), OpenTypeFont.read(self._font(done.face)))
            .map(lambda source, font: Build(ufo=source, font=font).with_metrics(metrics))
            .bind(lambda moved: self._written(done.face, moved, done.stamp.inputs, done.stamp.own))
            .map(lambda moved: copy.replace(done, stamp=moved.stamp))
        )

    # --- [CHECKING]

    async def check(self, family: tuple[Faces, ...], /) -> Outcome[tuple[Built, ...]]:
        """Builds a family and checks its selected fonts, each in a worker process."""

        async def judged(builds: tuple[Built, ...], /) -> Outcome[tuple[Built, ...]]:
            return accumulated(await amap(partial(to_process.run_sync, self._checked, builds), (done for done in builds if done.face.postscript in self.selected)))

        return await (await self.build(family)).abind(judged)

    def _checked(self, family: tuple[Built, ...], done: Built, /) -> Outcome[Built]:
        """Returns a font that passes, measured anew where the record beside its set names other fonts, code or approval, or `UNMET` naming each finding."""
        record = RecordFile(path=self.output / "check" / f"{done.face.postscript}.json", decoder=msgspec.json.Decoder(_Verdict))

        def judged(approved: ShapingTests | None, /) -> Outcome[tuple[Finding, ...]]:
            identity = content_hash(_Verdict, self.judging, done.stamp.inputs, tuple(member.stamp.font for member in family), approved)
            match record.read():
                case Ok(_Verdict(identity=held, findings=findings)) if held == identity:
                    return Ok(findings)
                case _:
                    fonts = accumulated(OpenTypeFont.read(self._font(member.face)) for member in (done, *(member for member in family if member.face != done.face)))
                    return (
                        combined(fonts, OpenTypeFont.read(self.root / done.face.original))
                        .bind(lambda held, original: checked(held[0], done.face, original=original, approved=approved, family=held[1:]))
                        .bind(lambda findings: record.write(_Verdict(identity=identity, findings=findings)).map(lambda _: findings))
                    )

        def met(findings: tuple[Finding, ...], /) -> Outcome[Built]:
            match tuple(Fault(reason=Reason.UNMET, subject=done.face.postscript, member=str(finding)) for finding in findings):
                case (first, *rest):
                    return Error((first, *rest))
                case _:
                    return Ok(done)

        return self._approval(done.face).found().bind(lambda found: judged(found.to_optional())).bind(met)

    # --- [RELEASING]

    async def approve(self, family: tuple[Faces, ...], /) -> Outcome[tuple[Built, ...]]:
        """Builds a family and records the shaping of its selected text faces as approved."""
        return (await self.build(family)).bind(
            lambda builds: accumulated(
                OpenTypeFont.read(self._font(done.face)).bind(lambda font: self._approval(done.face).write(ShapingTests.of(font, done.face.coverage.corpus))).map(lambda _: done)
                for done in builds
                if done.face.postscript in self.selected and isinstance(done.face, Face)
            )
        )

    def publish(self, destination: Path, done: Built, /) -> Outcome[Built]:
        """Writes a checked font into a folder as TrueType and WOFF2."""
        path = destination / self._font(done.face).name
        return OpenTypeFont.read(self._font(done.face)).bind(lambda font: accumulated(starmap(atomic_write, ((path, font.data), (path.with_suffix(".woff2"), font.woff2))))).map(lambda _: done)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _sources(package: str, /) -> Outcome[dict[str, ContentHash]]:
    """Hash of each file of an installed package by its path inside it, compiled bytecode left out."""
    with resources.as_file(resources.files(package)) as root:
        return keyed((str(path.relative_to(root)), file_hash(path)) for path in sorted(root.rglob("*")) if path.is_file() and "__pycache__" not in path.parts)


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
