"""Face builds of a declared set across worker processes: sources reconciled from originals, binaries, inputs hashes that skip unchanged faces and checks, approvals, and publication."""

from contextlib import ExitStack
from datetime import timedelta
from functools import cache, partial
from importlib import metadata
from importlib.util import find_spec
from pathlib import Path
import sys
from typing import get_args, override, Self
lazy from collections import Counter
lazy from collections.abc import Callable, Iterable
lazy import hashlib
lazy from io import BytesIO
lazy from itertools import groupby, starmap
lazy import time

from expression.extra.result import catch
import msgspec
from rasm.typography.faces.glyphs import VerticalMetrics
from rasm.typography.shaping.corpus import Corpus
lazy from anyio import amap, to_process, to_thread
lazy from expression import Error, Ok, Option
lazy from fontTools.ttLib import TTFont, TTLibError
lazy from fontTools.ufoLib import UFOReader
lazy from fontTools.ufoLib.errors import UFOLibError
lazy from packaging.markers import prepare_environment
lazy from packaging.requirements import Requirement
lazy from packaging.utils import canonicalize_name
lazy from rasm.typography.faces.coverage import Coverage
lazy from rasm.typography.rules.plans import planned, Rules
lazy import ufoLib2

from rasm.foundry.checks import Check, findings, inspected, ran
from rasm.foundry.declaration import Declared, Faces, FontSet
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes, RecordFile
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.traversal import reachable
from rasm.typography.shaping.expectations import Expected
lazy from rasm.typography.builds import compressed, constructed, Construction, metered
lazy from rasm.typography.faces.declaration import Face, OrnamentFace
lazy from rasm.typography.faces.joining import fetched
lazy from rasm.typography.requirements import Expectations, Finding, requirements, verified
lazy from rasm.typography.rules.metrics import Metrics
lazy from rasm.typography.shaping.runs import Binary

# --- [TYPES] ----------------------------------------------------------------------------


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Result of one action on one face: binary hash, whether a current build was kept, and the face's own duration, a failed requirement answering in `UNMET` and no report."""

    face: str
    duration: timedelta
    hash: str | None = None
    current: bool = False

    @override
    def __str__(self) -> str:
        """Returns the face, how long it took, and whether its build was kept."""
        return f"{self.face}, {self.duration.total_seconds():.1f} s{', unchanged' if self.current else ''}"


class _Stamp(msgspec.Struct, frozen=True, array_like=True):
    inputs: ContentHash
    hash: str
    own: VerticalMetrics
    metrics: VerticalMetrics


class _Built(msgspec.Struct, frozen=True, kw_only=True):
    face: Faces
    path: Path
    stamp: _Stamp
    duration: timedelta = timedelta()
    current: bool = False


class _Verdict(msgspec.Struct, frozen=True, kw_only=True):
    """Check report of one face: the identity of everything its measures read, and every finding they gave."""

    identity: ContentHash
    findings: tuple[Finding, ...]


def _unbuilt(face: Faces, _original: Binary, _inputs: ContentHash, /) -> Outcome[_Built]:
    return Error(Fault.of(Reason.ABSENT, face.postscript, member="current build"))


class Builds(msgspec.Struct, frozen=True, kw_only=True):
    """One invocation's declaration, corpus, cache folder, and selected faces with the hashes of their shared inputs, plain values each worker process receives whole."""

    declaration: Declared
    texts: Corpus
    cache: Path
    selected: tuple[Faces, ...]
    shared: ContentHash
    rules: frozendict[str, bytes]
    checking: tuple[tuple[str, bytes], ...]

    @classmethod
    def opened(cls, declaration: Path, name: str | None, /, *, output: Path, cache: Path) -> Outcome[Self]:
        """Reads selected faces and their corpus and fingerprints their sources, interpreter, and dependency closure."""
        match RecordFile(path=declaration, decoder=msgspec.json.Decoder(FontSet)).read():
            case Error() as error:
                return error
            case Ok(fonts):
                held = Declared(set=fonts, root=declaration.parent, output=output)

        tools = (__name__.rpartition(".")[0], constructed.__module__.rpartition(".")[0])
        package = canonicalize_name(tools[0])
        checked = tuple(sorted({verified.__module__, Expected.__module__, inspected.__module__}))
        rules = {rule.__module__ for rule in (*get_args(Rules.__value__), Metrics)}
        return combined(
            RecordFile(path=held.corpus, decoder=msgspec.json.Decoder(Corpus)).read(),
            _closure(package).map_error(partial(Fault.of, Reason.UNREADABLE, f"{package} dependency closure")),
            fonts.selected(name),
            _fingerprinted(tools).map_error(partial(Fault.of, Reason.UNREADABLE, tools)),
        ).map(
            lambda texts, closure, selected, modules: cls(
                declaration=held,
                texts=texts,
                cache=cache,
                selected=selected,
                shared=content_hash(cls, texts, closure, sys.version_info, sys.platform, tuple((module, modules[module]) for module in sorted(modules.keys() - checked - rules))),
                rules=frozendict({module: modules[module] for module in rules}),
                checking=tuple((module, modules[module]) for module in checked),
            )
        )

    # --- [INPUTS]

    def _inputs(self, original: Binary, face: Faces, /) -> ContentHash:
        """Hashes the shared inputs and the face's original, declaration, plan, and rule implementations."""
        plan = planned(face)
        return content_hash(_Stamp, self.shared, original.data, face, plan, tuple((name, self.rules[name]) for name in sorted({type(rule).__module__ for rule in plan})))

    def _kept(self, replace: Callable[[Faces, Binary, ContentHash], Outcome[_Built]], face: Faces, original: Binary, /) -> Outcome[_Built]:
        """Reads a build whose recorded hashes still match its inputs and stored binary, with the vertical metrics its stamp records, else compiles one through a step, flagging a kept build."""
        inputs = self._inputs(original, face)
        path = self.declaration.binary(face)
        return (
            RecordFile(path=self.declaration.stamp(face), decoder=msgspec.json.Decoder(_Stamp))
            .read()
            .to_option()
            .filter(lambda stamp: stamp.inputs == inputs)
            .filter(lambda stamp: read_bytes(path).map(_hashed) == Ok(stamp.hash))
            .map(lambda stamp: Ok(_Built(face=face, path=path, stamp=stamp, current=True)))
            .default_with(partial(replace, face, original, inputs))
        )

    # --- [BUILD]

    def _made(self, face: Faces, original: Binary, /) -> Outcome[Construction]:
        """Constructs a face from its original and writes its UFO source through ufoLib2, replacing the held source in one atomic step."""
        path = self.declaration.source(face)
        return (
            fetched(self.cache)
            .bind(lambda joinings: constructed(original, face, self.texts, joinings=joinings))
            .bind(lambda made: atomic_write(path, lambda stage: catch(made.ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, path))).map(lambda _: made))
        )

    def _built(self, face: Faces, original: Binary, inputs: ContentHash, /) -> Outcome[_Built]:
        """Constructs a face, writes its binary at the vertical metrics its own drawing measures, and records the build beside it."""
        return self._made(face, original).bind(lambda made: made.compiled().bind(partial(self._stored, face, inputs, made.source.metrics)))

    def _stored(self, face: Faces, inputs: ContentHash, own: VerticalMetrics, data: bytes, /, *, metrics: VerticalMetrics | None = None) -> Outcome[_Built]:
        """Writes a face's binary and records beside it the build's inputs and bytes hashes, its own vertical metrics, and the ones the binary holds."""
        stamp = _Stamp(inputs, _hashed(data), own, own if metrics is None else metrics)
        return atomic_write(self.declaration.binary(face), data).bind(
            lambda path: RecordFile(path=self.declaration.stamp(face), decoder=msgspec.json.Decoder(_Stamp)).written(stamp).map(lambda _: _Built(face=face, path=path, stamp=stamp))
        )

    def _aligned(self, members: tuple[_Built, ...], /) -> Outcome[frozendict[Path, _Built]]:
        """Aligns current family builds to the tallest face's line metrics and greatest Windows extents."""
        held = {done.face.postscript: done for done in members}
        builds = tuple(
            *([done] if (done := held.get(face.postscript)) is not None else self._staged(face).to_option().to_list())
            for face in self.declaration.set.faces
            if face.typographic == members[0].face.typographic
        )
        tallest = max((done.stamp.own for done in builds), key=lambda own: own.ascender - own.descender)
        win_ascent, win_descent = max(done.stamp.own.win_ascent for done in builds), max(done.stamp.own.win_descent for done in builds)
        return accumulated(
            Ok(done) if done.stamp.metrics == metrics else self._realigned(done, metrics)
            for done in builds
            for metrics in (msgspec.structs.replace(done.stamp.own, ascender=tallest.ascender, descender=tallest.descender, win_ascent=win_ascent, win_descent=win_descent),)
        ).map(lambda moved: frozendict({done.path: done for done in moved}))

    def _realigned(self, done: _Built, metrics: VerticalMetrics, /) -> Outcome[_Built]:
        """Writes a build's UFO source and then its binary at a family's vertical metrics, and records the build, `UNREADABLE` for a stored binary or source fontTools refuses."""
        source, buffer = self.declaration.source(done.face), BytesIO()
        with ExitStack() as opened:
            match combined(
                read_bytes(done.path).bind(
                    lambda data: (
                        catch(TTFont, exception=TTLibError)(BytesIO(data), lazy=True, recalcBBoxes=False, recalcTimestamp=False)
                        .map(opened.enter_context)
                        .map_error(partial(Fault.of, Reason.UNREADABLE, done.path))
                    )
                ),
                catch(ufoLib2.Font.open, exception=UFOLibError)(source, lazy=False).map_error(partial(Fault.of, Reason.UNREADABLE, source)),
            ).outcome:
                case Ok((font, ufo)):
                    metered(font, ufo.info, metrics)
                    font.save(buffer)
                case Error() as faults:
                    return faults
        return atomic_write(source, lambda stage: catch(ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, source))).bind(
            lambda _: self._stored(done.face, done.stamp.inputs, done.stamp.own, buffer.getvalue(), metrics=metrics).map(lambda aligned: msgspec.structs.replace(done, stamp=aligned.stamp))
        )

    def _staged(self, face: Faces, /, *, replace: Callable[[Faces, Binary, ContentHash], Outcome[_Built]] = _unbuilt) -> Outcome[_Built]:
        """Reads the current build or applies the supplied fallback and reports elapsed time and reuse."""
        started = time.monotonic_ns()

        return read_bytes(self.declaration.original(face)).bind(Binary.of).bind(partial(self._kept, replace, face)).map(lambda done: msgspec.structs.replace(done, duration=_elapsed(started)))

    # --- [VERIFICATION]

    def _met(self, done: _Built, verdict: _Verdict, /) -> Outcome[_Built]:
        """Returns the accepted build or `UNMET` with the missed requirements and report path."""
        counts = Counter(finding.requirement for finding in verdict.findings)
        return (
            Error(Fault.of(Reason.UNMET, done.face.postscript, self.declaration.check(done.face), member=", ".join(f"{count} {requirement}" for requirement, count in counts.items())))
            if counts
            else Ok(done)
        )

    def _measured(self, done: _Built, approval: Outcome[tuple[Option[Expected], ContentHash]], checks: Outcome[tuple[Check, ...]], /) -> Outcome[_Built]:
        """Measures the stored binary and records findings from its design requirements, Fontspector, and OTS."""
        started, face = time.monotonic_ns(), done.face
        coverage: Outcome[Coverage]
        match face:
            case Face(genre=genre):
                external, coverage = findings(done.path, checks), Ok(genre.coverage)
            case OrnamentFace():
                external = findings(done.path, checks, exempt=frozenset({"opentype/monospace"}))
                source = self.declaration.source(face)
                coverage = catch(_ufo_coverage, exception=UFOLibError)(source).map_error(partial(Fault.of, Reason.UNREADABLE, source))

        return (
            combined(read_bytes(done.path).bind(Binary.of), read_bytes(self.declaration.original(face)).bind(Binary.of), coverage, approval, fetched(self.cache))
            .bind(
                lambda binary, original, covered, prepared, joinings: verified(binary, face, original=original, coverage=covered, approved=prepared[0], corpus=self.texts, joinings=joinings).map(
                    lambda held: _Verdict(identity=prepared[1], findings=(*external, *held))
                )
            )
            .bind(lambda verdict: atomic_write(self.declaration.check(face), msgspec.json.format(msgspec.json.encode(verdict))).map(lambda _: verdict))
            .bind(lambda verdict: self._met(msgspec.structs.replace(done, duration=done.duration + _elapsed(started)), verdict))
        )

    async def _settled(self) -> list[Outcome[_Built]]:
        """Stages every face across worker processes, compiling each without a current build, then aligns each typographic family's vertical metrics in a worker process per family, a family's alignment fault answering for each of its staged faces."""
        held = await _across(partial(self._staged, replace=self._built), self.selected)
        families = tuple(
            tuple(members) for _, members in groupby(sorted((*outcome.to_option().to_list() for outcome in held), key=lambda done: done.face.typographic), key=lambda done: done.face.typographic)
        )
        aligned = {done.path: outcome for members, outcome in zip(families, await _across(self._aligned, families), strict=True) for done in members}

        return [outcome.bind(lambda done: aligned[done.path].map(lambda moved: moved[done.path])) for outcome in held]

    async def _verified(self, held: list[Outcome[_Built]], /) -> Outcome[tuple[_Built, ...]]:
        """Reuses current verdicts and measures stale faces in parallel after one Fontspector run over their families."""
        kept = tuple(*outcome.to_option().to_list() for outcome in held)
        files = {folder: tuple(sorted(folder.glob(f"*{suffix}"))) for folder, suffix in {(done.path.parent, done.path.suffix) for done in kept}}
        listings = {folder: tuple((path.name, read_bytes(path).map(_hashed).default_value(None)) for path in paths) for folder, paths in files.items()}
        version = (await to_thread.run_sync(ran, "fontspector", "--version")).default_value(b"")

        def approval(done: _Built, /) -> Outcome[tuple[Option[Expected], ContentHash]]:
            return (
                RecordFile(path=self.declaration.approved(done.face), decoder=msgspec.json.Decoder(Expected))
                .found()
                .map(lambda held: (held, content_hash(_Verdict, done.stamp.inputs, listings[done.path.parent], held.to_optional(), self.checking, version)))
            )

        approvals = {done.path: approval(done) for done in kept}
        records = {
            done.path: found
            for done in kept
            for found in RecordFile(path=self.declaration.check(done.face), decoder=msgspec.json.Decoder(_Verdict)).read().to_option().to_list()
            if approvals[done.path].map(lambda prepared: prepared[1]) == Ok(found.identity)
        }
        stale = tuple(*files[folder] for folder in dict.fromkeys(done.path.parent for done in kept if done.path not in records))
        checks = await to_thread.run_sync(inspected, stale) if stale else Ok(frozendict())

        async def verdict(done: _Built, /) -> Outcome[_Built]:
            match records.get(done.path):
                case None:
                    return await to_process.run_sync(self._measured, done, approvals[done.path], checks.map(lambda results: results[done.path]))
                case found:
                    return self._met(done, found)

        return accumulated(await amap(lambda outcome: outcome.abind(verdict), held))

    # --- [ACTIONS]

    async def source(self) -> Outcome[tuple[Report, ...]]:
        """Writes UFO sources from the selected originals."""
        return accumulated(await _across(self._sourced, self.selected))

    async def build(self) -> Outcome[tuple[Report, ...]]:
        """Builds the selected faces and aligns their family metrics."""
        return accumulated(await self._settled()).map(_reports)

    async def check(self) -> Outcome[tuple[Report, ...]]:
        """Measures requirements for the selected current builds."""
        return (await self._verified(await _across(self._staged, self.selected))).map(_reports)

    async def approve(self) -> Outcome[tuple[Report, ...]]:
        """Writes shaping approvals for the selected current builds."""
        return accumulated(await _across(self._approved, self.selected))

    async def run(self) -> Outcome[tuple[Report, ...]]:
        """Builds selected faces, aligns their metrics, and measures requirements."""
        return (await self._verified(await self._settled())).map(_reports)

    async def publish(self, /, destination: Path) -> Outcome[tuple[Report, ...]]:
        """Publishes the selected builds after every face passes verification."""
        match await self._verified(await _across(self._staged, self.selected)):
            case Ok(builds):
                return accumulated(await _across(partial(_published, destination), builds))
            case Error() as error:
                return error

    def _sourced(self, face: Faces, /) -> Outcome[Report]:
        """Writes a face's UFO source from its original."""
        started = time.monotonic_ns()
        return read_bytes(self.declaration.original(face)).bind(Binary.of).bind(partial(self._made, face)).map(lambda _: Report(face=face.postscript, duration=_elapsed(started)))

    def _approved(self, face: Faces, /) -> Outcome[Report]:
        """Writes the shaping approval of a face's current build, `ABSENT` for a face no shaping requirement reads."""
        started = time.monotonic_ns()
        return (
            self._staged(face) if any(isinstance(requirement, Expectations) for requirement in requirements(face)) else Error(Fault.of(Reason.ABSENT, face.postscript, member="shaping requirement"))
        ).bind(
            lambda done: (
                read_bytes(done.path)
                .bind(Binary.of)
                .bind(lambda binary: atomic_write(self.declaration.approved(face), Expected.of(binary, self.texts).encoded))
                .map(lambda _: Report(face=face.postscript, duration=_elapsed(started), hash=done.stamp.hash))
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _elapsed(started: int, /) -> timedelta:
    return timedelta(microseconds=(time.monotonic_ns() - started) // 1_000)


def _hashed(data: bytes, /) -> str:
    return hashlib.sha256(data).hexdigest()


async def _across[T, R](step: Callable[[T], R], items: Iterable[T], /) -> list[R]:
    """Runs one step per item across worker processes, its results in item order."""
    return await amap(partial(to_process.run_sync, step), items)


@cache
def _installed(name: str, /) -> tuple[str, tuple[Requirement, ...]]:
    distribution = metadata.distribution(name)
    return distribution.version, tuple(map(Requirement, distribution.requires or ()))


@catch(exception=metadata.PackageNotFoundError)
def _closure(package: str, /) -> frozendict[str, str]:
    return frozendict({name: _installed(name)[0] for name, _ in reachable(((package, frozenset[str]()),), _required)})


def _required(held: tuple[str, frozenset[str]], /) -> Iterable[tuple[str, frozenset[str]]]:
    name, extras = held
    environment = prepare_environment({"extra": extras})
    return (
        (canonicalize_name(requirement.name), frozenset(requirement.extras)) for requirement in _installed(name)[1] if requirement.marker is None or requirement.marker.evaluate_prepared(environment)
    )


@catch(exception=OSError)
def _fingerprinted(packages: tuple[str, ...], /) -> frozendict[str, bytes]:
    return frozendict({
        ".".join((package, *(parts[:-1] if path.stem == "__init__" else parts))): hashlib.sha256(path.read_bytes()).digest()
        for package in packages
        if (spec := find_spec(package)) is not None
        for location in spec.submodule_search_locations or ()
        for root in (Path(location),)
        for path in sorted(root.rglob("*.py"))
        for parts in (path.relative_to(root).with_suffix("").parts,)
    })


def _ufo_coverage(source: Path, /) -> Coverage:
    with UFOReader(source) as reader, reader.getGlyphSet() as glyphs:
        return Coverage(required=frozenset(*codes for codes in glyphs.getUnicodes().values()), excluded=(), blocks=frozenset())


def _reports(builds: tuple[_Built, ...], /) -> tuple[Report, ...]:
    return tuple(Report(face=done.face.postscript, duration=done.duration, hash=done.stamp.hash, current=done.current) for done in builds)


def _published(destination: Path, done: _Built, /) -> Outcome[Report]:
    started = time.monotonic_ns()
    target = destination / done.path.name
    return (
        read_bytes(done.path)
        .filter_with(lambda data: _hashed(data) == done.stamp.hash, lambda _: Fault.of(Reason.ABSENT, done.face.postscript, member="verified build"))
        .bind(lambda data: accumulated(starmap(atomic_write, ((target, data), (target.with_suffix(".woff2"), compressed(data))))))
        .map(lambda _: Report(face=done.face.postscript, duration=_elapsed(started), hash=done.stamp.hash))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Builds", "Report"]
