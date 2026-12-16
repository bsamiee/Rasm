"""Face builds of a declared set across worker processes: sources reconciled from originals, binaries, inputs hashes that skip unchanged faces and checks, approvals, and publication."""

from datetime import timedelta
from enum import auto, StrEnum
from functools import cache, partial
from importlib import metadata
from pathlib import Path
import sys
from typing import Annotated, Final, get_args, Self
lazy from collections import Counter
lazy from collections.abc import Callable, Iterable
lazy import hashlib
lazy from io import BytesIO
lazy from itertools import groupby
lazy import time

from cyclopts import Parameter
from expression.extra.result import catch
import msgspec
lazy from anyio import amap, to_process, to_thread
lazy from expression import Error, fst, Nothing, Ok, snd, Some
lazy from expression.extra import async_result
lazy from fontTools.ttLib import TTFont, TTLibError
lazy from fontTools.ufoLib import UFOReader
lazy from fontTools.ufoLib.errors import UFOLibError
lazy import ots
lazy from packaging.markers import prepare_environment
lazy from packaging.requirements import Requirement
lazy from packaging.utils import canonicalize_name
lazy import ufoLib2

from rasm import foundry, typography
from rasm.records import accumulated, combined, committed, content_hash, ContentHash, Fault, joined, Outcome, paired, reached, read, Reason, RecordFile
from rasm.typography.faces.glyphs import VerticalMetrics
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.expectations import Expected
lazy from rasm.typography.builds import compressed, constructed, Construction, metered
lazy from rasm.typography.faces.coverage import Coverage
lazy from rasm.typography.faces.declaration import Face, OrnamentFace
lazy from rasm.typography.faces.glyphs import fetched
lazy from rasm.typography.requirements import Expectations, Finding, requirements, verified
lazy from rasm.typography.rules.metrics import Metrics
lazy from rasm.typography.rules.plans import planned, Rules
lazy from rasm.typography.shaping.runs import Binary

from ._checks import Check, inspected, ran, Severity
from ._declaration import Declared, Faces, FontSet
lazy from ._cli import app, DISTRIBUTION

# --- [TYPES] ----------------------------------------------------------------------------


class Action(StrEnum):
    """Stage applied to each selected face: write its UFO source, compile it when changed, verify its build, approve its shaping, or build and verify."""

    SOURCE = auto()
    BUILD = auto()
    CHECK = auto()
    APPROVE = auto()
    RUN = auto()


# --- [MODELS] ---------------------------------------------------------------------------


class Built(msgspec.Struct, frozen=True, kw_only=True):
    """Built face binary with the inputs hash it read, the hash of the bytes it wrote, the vertical metrics its own drawing measures, and the ones its typographic family sets it to."""

    face: Faces
    path: Path
    inputs: ContentHash
    hash: str
    own: VerticalMetrics
    metrics: VerticalMetrics


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Result of one action on one face: binary hash, whether a current build was kept, and the face's own duration, a failed requirement answering in `UNMET` and no report."""

    face: str
    duration: timedelta
    hash: str | None = None
    current: bool = False

    def extended(self, started: int, /) -> Report:
        """Returns the report with the time since a monotonic start added."""
        return msgspec.structs.replace(self, duration=self.duration + _elapsed(started))


class _Verdict(msgspec.Struct, frozen=True, kw_only=True):
    """Check report of one face: the identity of everything its measures read, and every finding they gave."""

    identity: ContentHash
    findings: tuple[Finding, ...]


# --- [CODECS] ---------------------------------------------------------------------------

_EXPECTED_DECODER: Final = msgspec.json.Decoder(Expected)
_FONT_SET_DECODER: Final = msgspec.json.Decoder(FontSet)
_CORPUS_DECODER: Final = msgspec.json.Decoder(Corpus)
_STAMP_DECODER: Final = msgspec.json.Decoder(tuple[ContentHash, str, VerticalMetrics, VerticalMetrics])
_VERDICT_DECODER: Final = msgspec.json.Decoder(_Verdict)

# --- [SERVICES] -------------------------------------------------------------------------


class _Builds(msgspec.Struct, frozen=True, kw_only=True):
    """One invocation's declaration, corpus, cache folder, and selected faces with the hashes of their shared inputs, plain values each worker process receives whole."""

    # --- [STATE]

    declaration: Declared
    texts: Corpus
    cache: Path
    selected: tuple[Faces, ...]
    shared: ContentHash
    modules: frozendict[str, bytes]
    common: frozenset[str]
    checking: tuple[tuple[str, bytes], ...]

    # --- [INPUTS]

    @classmethod
    def opened(cls, declaration: Path, name: str | None, /, *, output: Path, cache: Path) -> Outcome[Self]:
        """Reads a set declaration, its corpus, and the installed dependency closure, selects the faces a name picks, and hashes the corpus, closure, interpreter, platform, and library and app sources once.

        Builds key on the installed version of every distribution the app requires, transitively, each requirement taken where its marker holds for the extras requesting it.
        Sources sort modules a build reads apart from check-only ones, and rule modules apart from the rest.

        Returns:
            Ok(builds), or every independent fault: `UNREADABLE` and `INVALID` for the declaration or corpus, `UNREADABLE` for a required distribution the environment lacks, `ABSENT` for an unknown name.
        """
        package = canonicalize_name(DISTRIBUTION.name)
        modules = frozendict({
            ".".join((module.__name__, *relative)): hashlib.sha256(path.read_bytes()).digest()
            for module in (foundry, typography)
            for root in (Path(module.__file__).parent,)
            for path in sorted(root.rglob("*.py"))
            for parts in (path.relative_to(root).with_suffix("").parts,)
            for relative in (parts[:-1] if path.stem == "__init__" else parts,)
        })
        checked = {verified.__module__, Expected.__module__, inspected.__module__}
        return (
            RecordFile(path=declaration, decoder=_FONT_SET_DECODER)
            .read()
            .map(lambda held: Declared(set=held, root=declaration.parent, output=output))
            .bind(
                lambda held: combined(
                    lambda texts, closure, selected: cls(
                        declaration=held,
                        texts=texts,
                        cache=cache,
                        selected=selected,
                        shared=content_hash(cls, texts, closure, sys.version_info, sys.platform),
                        modules=modules,
                        common=frozenset(modules.keys() - checked - {rule.__module__ for rule in (*get_args(Rules.__value__), Metrics)}),
                        checking=tuple((module, modules[module]) for module in sorted(checked)),
                    ),
                    RecordFile(path=held.corpus, decoder=_CORPUS_DECODER).read(),
                    _closure(package).map_error(partial(Fault.of, Reason.UNREADABLE, f"{package} dependency closure")),
                    Ok(tuple(face for face in held.set.faces if name is None or name in {held.set.name, face.family, face.typographic, face.postscript})).filter_with(
                        bool, lambda _: Fault.of(Reason.ABSENT, held.set.name, member=f"family or face {name}")
                    ),
                )
            )
        )

    def inputs(self, original: Binary, face: Faces, /) -> ContentHash:
        """Hashes what one face's build reads: the shared hash, its original, record and plan, and the modules outside the rules with the rule modules of its plan, check-only modules outside every identity."""
        plan = planned(face)
        return content_hash(Built, self.shared, original.data, face, plan, tuple((name, self.modules[name]) for name in sorted(self.common | {type(rule).__module__ for rule in plan})))

    def kept(self, face: Faces, original: Binary, build: Callable[[Faces, Binary, ContentHash], Outcome[Built]], /) -> Outcome[tuple[Built, bool]]:
        """Reads a build whose recorded hashes still match its inputs and stored binary, with the vertical metrics its stamp records, else compiles one through a step, flagging a kept build."""
        inputs = self.inputs(original, face)
        path = self.declaration.binary(face)
        match (
            read(self.declaration.stamp(face))
            .to_option()
            .bind(lambda raw: catch(_STAMP_DECODER.decode, exception=msgspec.DecodeError)(raw).to_option())
            .starmap(lambda held, digest, own, metrics: Built(face=face, path=path, inputs=held, hash=digest, own=own, metrics=metrics))
            .filter(lambda done: done.inputs == inputs)
            .filter(lambda done: read(path).map(_hashed) == Ok(done.hash))
        ):
            case Some(done):
                return Ok((done, True))
            case Nothing():
                return build(face, original, inputs).map(lambda done: (done, False))

    # --- [BUILD]

    def made(self, face: Faces, original: Binary, /) -> Outcome[Construction]:
        """Constructs a face from its original and writes its UFO source through ufoLib2, replacing the held source in one atomic step."""
        path = self.declaration.source(face)
        return (
            fetched(self.cache)
            .bind(lambda joinings: constructed(original, face, self.texts, joinings=joinings))
            .bind(lambda made: committed(path, lambda stage: catch(made.ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, path))).map(lambda _: made))
        )

    @staticmethod
    def refused(face: Faces, _original: Binary, _inputs: ContentHash, /) -> Outcome[Built]:
        """Refuses a face without a current build as `ABSENT`, naming the command that compiles one."""
        return Error(Fault.of(Reason.ABSENT, face.postscript, member=f"current build, run `{app.name[0]} {Action.BUILD}` first"))

    def built(self, face: Faces, original: Binary, inputs: ContentHash, /) -> Outcome[Built]:
        """Constructs a face, writes its binary at the vertical metrics its own drawing measures, and records the build beside it."""
        return self.made(face, original).bind(lambda made: made.compiled().bind(partial(self.stored, face, inputs, made.source.metrics, made.source.metrics)))

    def stored(self, face: Faces, inputs: ContentHash, own: VerticalMetrics, metrics: VerticalMetrics, data: bytes, /) -> Outcome[Built]:
        """Writes a face's binary and records beside it the build's inputs and bytes hashes, its own vertical metrics, and the ones the binary holds."""
        return (
            committed(self.declaration.binary(face), data)
            .map(lambda path: Built(face=face, path=path, inputs=inputs, hash=_hashed(data), own=own, metrics=metrics))
            .bind(lambda done: committed(self.declaration.stamp(face), msgspec.json.encode((done.inputs, done.hash, done.own, done.metrics))).map(lambda _: done))
        )

    def aligned(self, members: tuple[Built, ...], /) -> Outcome[frozendict[Path, Built]]:
        """Sets the builds of one typographic family and its other faces' current builds to the line metrics of the face whose own drawing reaches tallest and the farthest own win metrics, rewriting each build they move.

        Args:
            members: Current builds of one typographic family, at least one.

        Returns:
            Ok(builds) by binary path, each with its written hash, or every fault of a failed read or write.
        """
        held = {done.face.postscript for done in members}
        builds = (
            *members,
            *(done for face in self.declaration.set.faces if face.typographic == members[0].face.typographic and face.postscript not in held for done, _ in self.staged(face).to_option().to_list()),
        )
        tallest = max((done.own for done in builds), key=lambda own: own.ascender - own.descender)
        win_ascent, win_descent = max(done.own.win_ascent for done in builds), max(done.own.win_descent for done in builds)
        return accumulated(
            Ok(done) if done.metrics == metrics else self.realigned(done, metrics)
            for done in builds
            for metrics in (msgspec.structs.replace(done.own, ascender=tallest.ascender, descender=tallest.descender, win_ascent=win_ascent, win_descent=win_descent),)
        ).map(lambda moved: frozendict({done.path: done for done in moved}))

    def realigned(self, done: Built, metrics: VerticalMetrics, /) -> Outcome[Built]:
        """Writes a build's UFO source and then its binary at a family's vertical metrics, and records the build, `UNREADABLE` for a stored binary or source fontTools refuses."""
        source, buffer = self.declaration.source(done.face), BytesIO()
        opened = paired(
            read(done.path).bind(
                lambda data: catch(TTFont, exception=TTLibError)(BytesIO(data), lazy=True, recalcBBoxes=False, recalcTimestamp=False).map_error(partial(Fault.of, Reason.UNREADABLE, done.path))
            ),
            catch(ufoLib2.Font.open, exception=UFOLibError)(source, lazy=False).map_error(partial(Fault.of, Reason.UNREADABLE, source)),
        )
        match opened:
            case Ok((font, ufo)):
                metered(font, ufo.info, metrics)
                font.save(buffer)
                return committed(source, lambda stage: catch(ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, source))).bind(
                    lambda _: self.stored(done.face, done.inputs, done.own, metrics, buffer.getvalue())
                )
            case Error():
                return opened

    def staged(self, face: Faces, /, *, build: Callable[[Faces, Binary, ContentHash], Outcome[Built]] = refused) -> Outcome[tuple[Built, Report]]:
        """Reads a face's current build, compiling one through a given step where none is current, and reports the time and whether a current build was kept.

        Args:
            face: Declared face.
            build: Step compiling a face from its original and inputs hash, `refused` answering `ABSENT` for a face without a current build.

        Returns:
            Ok((build, report)), and every fault of a failed read or compile.
        """
        started = time.monotonic_ns()

        def reported(held: tuple[Built, bool], /) -> tuple[Built, Report]:
            done, current = held
            return done, Report(face=face.postscript, duration=_elapsed(started), hash=done.hash, current=current)

        return read(self.declaration.original(face)).bind(Binary.of).bind(lambda original: self.kept(face, original, build)).map(reported)

    # --- [VERIFICATION]

    def met(self, face: Faces, verdict: _Verdict, report: Report, /) -> Outcome[Report]:
        """Returns a face's report where its verdict holds no finding, `UNMET` naming each missed requirement's count and the check report otherwise."""
        counts = Counter(finding.requirement for finding in verdict.findings)
        return (
            Error(Fault.of(Reason.UNMET, face.postscript, self.declaration.check(face), member=", ".join(f"{count} {requirement}" for requirement, count in counts.items()))) if counts else Ok(report)
        )

    def covering(self, face: Faces, /) -> Outcome[Coverage]:
        """Returns the code points a built face answers for, a genre's for a text face and the mappings its written UFO states for an ornament face."""
        match face:
            case Face(genre=genre):
                return Ok(genre.coverage)
            case OrnamentFace():
                source = self.declaration.source(face)
                return (
                    catch(lambda: UFOReader(source).getGlyphSet().getUnicodes(), exception=UFOLibError)()
                    .map_error(partial(Fault.of, Reason.UNREADABLE, source))
                    .map(lambda mapped: Coverage(required=frozenset(*codes for codes in mapped.values()), excluded=(), blocks=frozenset()))
                )

    def measured(self, done: Built, report: Report, identity: ContentHash, checks: Outcome[tuple[Check, ...]], /) -> Outcome[Report]:
        """Verifies a stored build against its requirements and other programs' checks and writes its check report, compiling nothing.

        Args:
            done: Current build.
            report: Report of the build's staging, extended with this face's verification time.
            identity: Identity the check report records.
            checks: Fontspector results on the built file, from `inspected`.

        Findings join OTS acceptance of the built file as `sanitized` and its fontspector failures as `profile`, outside the monospace check an ornament face never meets.

        Returns:
            Ok(report), `UNMET` for findings, `FAILED` for a measure the native boolean refuses, `UNREADABLE` and `INVALID` for a stored file, and `UNWRITABLE` for the check report.
        """
        started, face = time.monotonic_ns(), done.face
        profile = checks.map(
            lambda held: tuple(
                Finding(requirement="profile", subject=check.check_id if result.code is None else f"{check.check_id} {result.code}", measured=result.severity, bound=Severity.WARN)
                for check in held
                if not (isinstance(face, OrnamentFace) and check.check_id == "opentype/monospace")
                for result in check.subresults
                if result.severity in {Severity.FAIL, Severity.ERROR, Severity.FATAL}
            )
        ).default_with(lambda faults: tuple(Finding(requirement="profile", subject=fault.subject, measured=fault.message, bound="measured") for fault in faults))
        sanitized = ots.sanitize(str(done.path), capture_output=True)
        refused = (
            ()
            if sanitized.returncode == 0
            else (Finding(requirement="sanitized", subject=done.path.name, measured=sanitized.stderr.decode().strip() or f"exit {sanitized.returncode}", bound="accepted"),)
        )
        return (
            joined(
                lambda binary, original, coverage, approved, joinings: verified(binary, face, original=original, coverage=coverage, approved=approved, corpus=self.texts, joinings=joinings),
                read(done.path).bind(Binary.of),
                read(self.declaration.original(face)).bind(Binary.of),
                self.covering(face),
                RecordFile(path=self.declaration.approved(face), decoder=_EXPECTED_DECODER).found(),
                fetched(self.cache),
            )
            .map(lambda findings: _Verdict(identity=identity, findings=(*refused, *profile, *findings)))
            .bind(lambda verdict: committed(self.declaration.check(face), msgspec.json.format(msgspec.json.encode(verdict))).map(lambda _: verdict))
            .bind(lambda verdict: self.met(face, verdict, report.extended(started)))
        )

    async def settled(self, faces: tuple[Faces, ...], /) -> list[Outcome[tuple[Built, Report]]]:
        """Stages every face across worker processes, compiling each without a current build, then aligns each typographic family's vertical metrics in a worker process per family, a family's alignment fault answering for each of its staged faces."""
        held = await _across(partial(self.staged, build=self.built), faces)
        families = tuple(
            tuple(members)
            for _, members in groupby(sorted((done for outcome in held for done, _ in outcome.to_option().to_list()), key=lambda done: done.face.typographic), key=lambda done: done.face.typographic)
        )
        aligned = {done.path: outcome for members, outcome in zip(families, await _across(self.aligned, families), strict=True) for done in members}

        def realigned(staged: Built, report: Report, /) -> Outcome[tuple[Built, Report]]:
            return aligned[staged.path].map(lambda moved: moved[staged.path]).map(lambda done: (done, msgspec.structs.replace(report, hash=done.hash)))

        return [outcome.bind(lambda pair: realigned(*pair)) for outcome in held]

    async def verified(self, held: list[Outcome[tuple[Built, Report]]], /) -> Outcome[tuple[Report, ...]]:
        """Measures in parallel each staged face whose check identity moved, and runs fontspector once before them over every face of each folder holding one.

        Args:
            held: Each selected face's build and staging report, or its staging faults.

        Returns:
            One report per face, or every face's faults: `UNMET` for a face with findings, a recorded verdict answering where its identity holds.
        """
        kept = tuple(done for outcome in held for done, _ in outcome.to_option().to_list())
        files = {folder: tuple(sorted(folder.glob(f"*{suffix}"))) for folder, suffix in {(done.path.parent, done.path.suffix) for done in kept}}
        listings = {folder: tuple((path.name, read(path).map(_hashed).default_value(None)) for path in paths) for folder, paths in files.items()}
        version = (await to_thread.run_sync(ran, "fontspector", "--version")).default_value(b"")
        identities = {
            done.path: content_hash(_Verdict, done.inputs, listings[done.path.parent], read(self.declaration.approved(done.face)).default_value(b""), self.checking, version) for done in kept
        }
        records = {
            done.path: found
            for done in kept
            for found in RecordFile(path=self.declaration.check(done.face), decoder=_VERDICT_DECODER).read().to_option().to_list()
            if found.identity == identities[done.path]
        }
        stale = tuple(dict.fromkeys(path for done in kept if done.path not in records for path in files[done.path.parent]))
        checks = await to_thread.run_sync(inspected, stale) if stale else Ok(frozendict())

        async def verdict(staged: tuple[Built, Report], /) -> Outcome[Report]:
            done, report = staged
            match records.get(done.path):
                case None:
                    return await to_process.run_sync(self.measured, done, report, identities[done.path], checks.map(lambda results: results[done.path]))
                case found:
                    return self.met(done.face, found, report)

        return accumulated(await amap(async_result.bind(verdict), held))

    # --- [ACTIONS]

    async def acted(self, action: Action, /) -> Outcome[tuple[Report, ...]]:
        """Runs an action over the selected faces across worker processes."""
        match action:
            case Action.SOURCE:
                return accumulated(await _across(self.sourced, self.selected))
            case Action.BUILD:
                return accumulated(outcome.map(snd) for outcome in await self.settled(self.selected))
            case Action.CHECK:
                return await self.verified(await _across(self.staged, self.selected))
            case Action.RUN:
                return await self.verified(await self.settled(self.selected))
            case Action.APPROVE:
                return accumulated(await _across(self.approved, self.selected))

    async def publication(self, destination: Path, /) -> Outcome[tuple[Report, ...]]:
        """Publishes the selected faces' current builds into a destination folder across worker processes, answering whole on their check before any copy."""
        checked = await self.verified(await _across(self.staged, self.selected))
        return accumulated(await _across(partial(self.published, destination), self.selected)) if checked.is_ok() else checked

    def sourced(self, face: Faces, /) -> Outcome[Report]:
        """Writes a face's UFO source from its original."""
        started = time.monotonic_ns()
        return read(self.declaration.original(face)).bind(Binary.of).bind(partial(self.made, face)).map(lambda _: Report(face=face.postscript, duration=_elapsed(started)))

    def approved(self, face: Faces, /) -> Outcome[Report]:
        """Writes the shaping approval of a face's current build, `ABSENT` for a face no shaping requirement reads."""
        started = time.monotonic_ns()
        return (
            (self.staged(face) if any(isinstance(requirement, Expectations) for requirement in requirements(face)) else Error(Fault.of(Reason.ABSENT, face.postscript, member="shaping requirement")))
            .map(fst)
            .bind(
                lambda done: (
                    read(done.path)
                    .bind(Binary.of)
                    .bind(lambda binary: committed(self.declaration.approved(face), Expected.of(binary, self.texts).encoded))
                    .map(lambda _: Report(face=face.postscript, duration=_elapsed(started), hash=done.hash))
                )
            )
        )

    def published(self, destination: Path, face: Faces, /) -> Outcome[Report]:
        """Writes a face's current build into a destination folder as TrueType and WOFF2, `UNWRITABLE` for a failed file operation."""
        started = time.monotonic_ns()
        target = destination / self.declaration.binary(face).name
        return (
            self
            .staged(face)
            .map(fst)
            .bind(
                lambda done: (
                    read(done.path)
                    .bind(lambda data: paired(committed(target, data), committed(target.with_suffix(".woff2"), compressed(data))))
                    .map(lambda _: Report(face=face.postscript, duration=_elapsed(started), hash=done.hash))
                )
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DIGESTS]


def _elapsed(started: int, /) -> timedelta:
    return timedelta(microseconds=(time.monotonic_ns() - started) // 1_000)


def _hashed(data: bytes, /) -> str:
    return hashlib.sha256(data).hexdigest()


# --- [CLOSURE]


@cache
def _installed(name: str, /) -> tuple[str, tuple[Requirement, ...]]:
    distribution = metadata.distribution(name)
    return distribution.version, tuple(map(Requirement, distribution.requires or ()))


def _required(held: tuple[str, frozenset[str]], /) -> Iterable[tuple[str, frozenset[str]]]:
    name, extras = held
    environment = prepare_environment({"extra": extras})
    return (
        (canonicalize_name(requirement.name), frozenset(requirement.extras)) for requirement in _installed(name)[1] if requirement.marker is None or requirement.marker.evaluate_prepared(environment)
    )


@catch(exception=metadata.PackageNotFoundError)
def _closure(package: str, /) -> frozendict[str, str]:
    return frozendict({name: _installed(name)[0] for name, _ in reached(((package, frozenset[str]()),), _required)})


# --- [ACTIONS]


async def _across[T, R](step: Callable[[T], R], items: Iterable[T], /) -> list[R]:
    """Runs one step per item across worker processes, its results in item order."""
    return await amap(lambda item: to_process.run_sync(step, item), items)


async def performed(action: Action, declaration: Path, /, name: str | None = None, *, output: Path, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Report, ...]]:
    """Runs an action across worker processes over each face a name selects in a set declaration, keeping every face's faults.

    Args:
        action: Stage to run.
        declaration: Set declaration TOML.
        name: Set, family, ornament set, typographic family, or PostScript name, `None` for the whole set.
        output: Folder the set's sources, binaries, and check reports write to.
        cache: Folder holding the pinned Unicode joining table, the tool's cache folder from the invocation.

    Builds key on the installed version of every distribution the app requires, transitively, each requirement taken where its marker holds for the extras requesting it.

    Returns:
        One report per face in declaration order, or every face's faults: `UNREADABLE` for a required distribution the environment lacks, `UNREADABLE` and `INVALID` for the declaration, corpus, or an approval,
        `OUTSIDE` for an original GSUB lookup kind or format the import holds no record for, `UNMET` for a build missing a requirement, `ABSENT` for an unknown name, a missing current build, a face a rule cannot measure, or
        an approval no requirement of the face reads, `FAILED` for failed hinting, a failed fontspector run or Unicode download, an outline operation the native boolean refuses,
        or feature code the compiler refuses, `UNWRITABLE` for an output.
    """
    return await _Builds.opened(declaration, name, output=output, cache=cache).abind(lambda builds: builds.acted(action))


async def publish(declaration: Path, destination: Path, /, name: str | None = None, *, output: Path, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Report, ...]]:
    """Publishes each face a name selects in a set declaration into a destination folder as TrueType and WOFF2, once every selected face's current build passes its check.

    Args:
        declaration: Set declaration TOML.
        destination: Folder the published files write to.
        name: Set, family, ornament set, typographic family, or PostScript name, `None` for the whole set.
        output: Folder the set's binaries and check reports live in.
        cache: Folder holding the pinned Unicode joining table, the tool's cache folder from the invocation.

    Returns:
        One report per face in declaration order, or every face's faults: the faults `performed` answers for its check, an `UNMET` check stopping the publication whole, and `UNWRITABLE` for a published file.
    """
    return await _Builds.opened(declaration, name, output=output, cache=cache).abind(lambda builds: builds.publication(destination))


# --- [COMMANDS] -------------------------------------------------------------------------

source = partial(performed, Action.SOURCE)
build = partial(performed, Action.BUILD)
check = partial(performed, Action.CHECK)
approve = partial(performed, Action.APPROVE)
run = partial(performed, Action.RUN)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Action", "Built", "Report", "performed", "publish"]
