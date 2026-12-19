"""Face builds of a declared set across worker processes: sources reconciled from originals, binaries, inputs hashes that skip unchanged faces and checks, approvals, and publication."""

from datetime import timedelta
from functools import cache, partial
from importlib import metadata
from importlib.util import find_spec
from pathlib import Path
import sys
from typing import get_args, Self
lazy from collections import Counter
lazy from collections.abc import Callable, Iterable
lazy import hashlib
lazy from io import BytesIO
lazy from itertools import groupby
lazy import time

from expression.extra.result import catch
import msgspec
lazy from anyio import amap, to_process, to_thread
lazy from expression import Error, Nothing, Ok, Option, Some
lazy from expression.extra import async_result
lazy from fontTools.ttLib import TTFont, TTLibError
lazy from fontTools.ufoLib import UFOReader
lazy from fontTools.ufoLib.errors import UFOLibError
lazy from packaging.markers import prepare_environment
lazy from packaging.requirements import Requirement
lazy from packaging.utils import canonicalize_name
lazy import ufoLib2

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.stores import committed, content_hash, ContentHash, read, RecordFile
from rasm.records.trees import reached
from rasm.typography.faces.glyphs import VerticalMetrics
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.expectations import Expected
lazy from rasm.typography.builds import compressed, constructed, Construction, metered
lazy from rasm.typography.faces.coverage import Coverage
lazy from rasm.typography.faces.declaration import Face, OrnamentFace
lazy from rasm.typography.faces.joining import fetched
lazy from rasm.typography.requirements import Expectations, Finding, requirements, verified
lazy from rasm.typography.rules.metrics import Metrics
lazy from rasm.typography.rules.plans import planned, Rules
lazy from rasm.typography.shaping.runs import Binary

from .checks import Check, findings, inspected, ran
from .declaration import Declared, Faces, FontSet

# --- [MODELS] ---------------------------------------------------------------------------


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Result of one action on one face: binary hash, whether a current build was kept, and the face's own duration, a failed requirement answering in `UNMET` and no report."""

    face: str
    duration: timedelta
    hash: str | None = None
    current: bool = False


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

    @property
    def report(self) -> Report:
        return Report(face=self.face.postscript, duration=self.duration, hash=self.stamp.hash, current=self.current)


class _Verdict(msgspec.Struct, frozen=True, kw_only=True):
    """Check report of one face: the identity of everything its measures read, and every finding they gave."""

    identity: ContentHash
    findings: tuple[Finding, ...]


# --- [SERVICES] -------------------------------------------------------------------------


class Builds(msgspec.Struct, frozen=True, kw_only=True):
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
        """Reads selected faces and their corpus and fingerprints their sources, interpreter, and dependency closure."""
        tools = (__name__.rpartition(".")[0], constructed.__module__.rpartition(".")[0])
        package = canonicalize_name(tools[0])
        checked = tuple(sorted({verified.__module__, Expected.__module__, inspected.__module__}))
        rules = {rule.__module__ for rule in (*get_args(Rules.__value__), Metrics)}
        return (
            RecordFile(path=declaration, decoder=msgspec.json.Decoder(FontSet))
            .read()
            .map(lambda held: Declared(set=held, root=declaration.parent, output=output))
            .bind(
                lambda held: combined(
                    lambda texts, closure, selected, modules: cls(
                        declaration=held,
                        texts=texts,
                        cache=cache,
                        selected=selected,
                        shared=content_hash(cls, texts, closure, sys.version_info, sys.platform),
                        modules=modules,
                        common=frozenset(modules.keys() - checked - rules),
                        checking=tuple((module, modules[module]) for module in checked),
                    ),
                    RecordFile(path=held.corpus, decoder=msgspec.json.Decoder(Corpus)).read(),
                    _closure(package).map_error(partial(Fault.of, Reason.UNREADABLE, f"{package} dependency closure")),
                    held.set.selected(name),
                    _fingerprinted(tools).map_error(partial(Fault.of, Reason.UNREADABLE, tools)),
                )
            )
        )

    def _inputs(self, original: Binary, face: Faces, /) -> ContentHash:
        """Hashes what one face's build reads: the shared hash, its original, record and plan, and the modules outside the rules with the rule modules of its plan, check-only modules outside every identity."""
        plan = planned(face)
        return content_hash(_Stamp, self.shared, original.data, face, plan, tuple((name, self.modules[name]) for name in sorted(self.common | {type(rule).__module__ for rule in plan})))

    def _kept(self, face: Faces, original: Binary, build: Callable[[Faces, Binary, ContentHash], Outcome[_Built]] | None, /) -> Outcome[_Built]:
        """Reads a build whose recorded hashes still match its inputs and stored binary, with the vertical metrics its stamp records, else compiles one through a step, flagging a kept build."""
        inputs = self._inputs(original, face)
        path = self.declaration.binary(face)
        match (
            RecordFile(path=self.declaration.stamp(face), decoder=msgspec.json.Decoder(_Stamp))
            .read()
            .to_option()
            .filter(lambda stamp: stamp.inputs == inputs)
            .filter(lambda stamp: read(path).map(_hashed) == Ok(stamp.hash))
        ):
            case Some(stamp):
                return Ok(_Built(face=face, path=path, stamp=stamp, current=True))
            case Nothing():
                return Error(Fault.of(Reason.ABSENT, face.postscript, member="current build")) if build is None else build(face, original, inputs)

    # --- [BUILD]

    def _made(self, face: Faces, original: Binary, /) -> Outcome[Construction]:
        """Constructs a face from its original and writes its UFO source through ufoLib2, replacing the held source in one atomic step."""
        path = self.declaration.source(face)
        return (
            fetched(self.cache)
            .bind(lambda joinings: constructed(original, face, self.texts, joinings=joinings))
            .bind(lambda made: committed(path, lambda stage: catch(made.ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, path))).map(lambda _: made))
        )

    def _built(self, face: Faces, original: Binary, inputs: ContentHash, /) -> Outcome[_Built]:
        """Constructs a face, writes its binary at the vertical metrics its own drawing measures, and records the build beside it."""
        return self._made(face, original).bind(lambda made: made.compiled().bind(partial(self._stored, face, inputs, made.source.metrics)))

    def _stored(self, face: Faces, inputs: ContentHash, own: VerticalMetrics, data: bytes, /, *, metrics: VerticalMetrics | None = None) -> Outcome[_Built]:
        """Writes a face's binary and records beside it the build's inputs and bytes hashes, its own vertical metrics, and the ones the binary holds."""
        stamp = _Stamp(inputs, _hashed(data), own, own if metrics is None else metrics)
        return committed(self.declaration.binary(face), data).bind(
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
        opened = paired(
            read(done.path).bind(
                lambda data: catch(TTFont, exception=TTLibError)(BytesIO(data), lazy=True, recalcBBoxes=False, recalcTimestamp=False).map_error(partial(Fault.of, Reason.UNREADABLE, done.path))
            ),
            catch(ufoLib2.Font.open, exception=UFOLibError)(source, lazy=False).map_error(partial(Fault.of, Reason.UNREADABLE, source)),
        )
        match opened:
            case Ok((font, ufo)):
                with font:
                    metered(font, ufo.info, metrics)
                    font.save(buffer)
                return committed(source, lambda stage: catch(ufo.save, exception=OSError)(stage).map_error(partial(Fault.of, Reason.UNWRITABLE, source))).bind(
                    lambda _: self._stored(done.face, done.stamp.inputs, done.stamp.own, buffer.getvalue(), metrics=metrics).map(lambda aligned: msgspec.structs.replace(done, stamp=aligned.stamp))
                )
            case Error():
                return opened

    def _staged(self, face: Faces, /, *, build: Callable[[Faces, Binary, ContentHash], Outcome[_Built]] | None = None) -> Outcome[_Built]:
        """Reads the current build or applies the supplied fallback and reports elapsed time and reuse."""
        started = time.monotonic_ns()

        return (
            read(self.declaration.original(face)).bind(Binary.of).bind(lambda original: self._kept(face, original, build)).map(lambda done: msgspec.structs.replace(done, duration=_elapsed(started)))
        )

    # --- [VERIFICATION]

    def _met(self, done: _Built, verdict: _Verdict, /) -> Outcome[Report]:
        """Returns a face's report where its verdict holds no finding, `UNMET` naming each missed requirement's count and the check report otherwise."""
        counts = Counter(finding.requirement for finding in verdict.findings)
        return (
            Error(Fault.of(Reason.UNMET, done.face.postscript, self.declaration.check(done.face), member=", ".join(f"{count} {requirement}" for requirement, count in counts.items())))
            if counts
            else Ok(done.report)
        )

    def _covering(self, face: Faces, /) -> Outcome[Coverage]:
        """Returns the code points a built face answers for, a genre's for a text face and the mappings its written UFO states for an ornament face."""
        match face:
            case Face(genre=genre):
                return Ok(genre.coverage)
            case OrnamentFace():
                source = self.declaration.source(face)

                def codepoints() -> frozenset[int]:
                    with UFOReader(source) as reader, reader.getGlyphSet() as glyphs:
                        return frozenset(*codes for codes in glyphs.getUnicodes().values())

                return (
                    catch(codepoints, exception=UFOLibError)()
                    .map_error(partial(Fault.of, Reason.UNREADABLE, source))
                    .map(lambda required: Coverage(required=required, excluded=(), blocks=frozenset()))
                )

    def _measured(self, done: _Built, approval: Outcome[tuple[Option[Expected], ContentHash]], checks: Outcome[tuple[Check, ...]], /) -> Outcome[Report]:
        """Measures the stored binary and records findings from its design requirements, Fontspector, and OTS."""
        started, face = time.monotonic_ns(), done.face
        external = findings(done.path, checks, exempt=frozenset({"opentype/monospace"}) if isinstance(face, OrnamentFace) else frozenset())
        return (
            joined(
                lambda binary, original, coverage, prepared, joinings: verified(binary, face, original=original, coverage=coverage, approved=prepared[0], corpus=self.texts, joinings=joinings).map(
                    lambda held: _Verdict(identity=prepared[1], findings=(*external, *held))
                ),
                read(done.path).bind(Binary.of),
                read(self.declaration.original(face)).bind(Binary.of),
                self._covering(face),
                approval,
                fetched(self.cache),
            )
            .bind(lambda verdict: committed(self.declaration.check(face), msgspec.json.format(msgspec.json.encode(verdict))).map(lambda _: verdict))
            .bind(lambda verdict: self._met(msgspec.structs.replace(done, duration=done.duration + _elapsed(started)), verdict))
        )

    async def _settled(self) -> list[Outcome[_Built]]:
        """Stages every face across worker processes, compiling each without a current build, then aligns each typographic family's vertical metrics in a worker process per family, a family's alignment fault answering for each of its staged faces."""
        held = await _across(partial(self._staged, build=self._built), self.selected)
        families = tuple(
            tuple(members) for _, members in groupby(sorted((*outcome.to_option().to_list() for outcome in held), key=lambda done: done.face.typographic), key=lambda done: done.face.typographic)
        )
        aligned = {done.path: outcome for members, outcome in zip(families, await _across(self._aligned, families), strict=True) for done in members}

        return [outcome.bind(lambda done: aligned[done.path].map(lambda moved: moved[done.path])) for outcome in held]

    async def _verified(self, held: list[Outcome[_Built]], /) -> Outcome[tuple[Report, ...]]:
        """Reuses current verdicts and measures stale faces in parallel after one Fontspector run over their families."""
        kept = tuple(*outcome.to_option().to_list() for outcome in held)
        files = {folder: tuple(sorted(folder.glob(f"*{suffix}"))) for folder, suffix in {(done.path.parent, done.path.suffix) for done in kept}}
        listings = {folder: tuple((path.name, read(path).map(_hashed).default_value(None)) for path in paths) for folder, paths in files.items()}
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
        stale = tuple(dict.fromkeys(path for done in kept if done.path not in records for path in files[done.path.parent]))
        checks = await to_thread.run_sync(inspected, stale) if stale else Ok(frozendict())

        async def verdict(done: _Built, /) -> Outcome[Report]:
            match records.get(done.path):
                case None:
                    return await to_process.run_sync(self._measured, done, approvals[done.path], checks.map(lambda results: results[done.path]))
                case found:
                    return self._met(done, found)

        return accumulated(await amap(async_result.bind(verdict), held))

    # --- [ACTIONS]

    async def source(self) -> Outcome[tuple[Report, ...]]:
        """Writes UFO sources from the selected originals."""
        return accumulated(await _across(self._sourced, self.selected))

    async def build(self) -> Outcome[tuple[Report, ...]]:
        """Builds the selected faces and aligns their family metrics."""
        return accumulated(outcome.map(lambda done: done.report) for outcome in await self._settled())

    async def check(self) -> Outcome[tuple[Report, ...]]:
        """Measures requirements for the selected current builds."""
        return await self._verified(await _across(self._staged, self.selected))

    async def approve(self) -> Outcome[tuple[Report, ...]]:
        """Writes shaping approvals for the selected current builds."""
        return accumulated(await _across(self._approved, self.selected))

    async def run(self) -> Outcome[tuple[Report, ...]]:
        """Builds selected faces, aligns their metrics, and measures requirements."""
        return await self._verified(await self._settled())

    async def publish(self, destination: Path, /) -> Outcome[tuple[Report, ...]]:
        """Publishes the selected builds after every face passes verification."""
        staged = await _across(self._staged, self.selected)

        async def published(_: tuple[Report, ...], /) -> Outcome[tuple[Report, ...]]:
            return accumulated(await _across(partial(_published, destination), (*outcome.to_option().to_list() for outcome in staged)))

        return await (await self._verified(staged)).abind(published)

    def _sourced(self, face: Faces, /) -> Outcome[Report]:
        """Writes a face's UFO source from its original."""
        started = time.monotonic_ns()
        return read(self.declaration.original(face)).bind(Binary.of).bind(partial(self._made, face)).map(lambda _: Report(face=face.postscript, duration=_elapsed(started)))

    def _approved(self, face: Faces, /) -> Outcome[Report]:
        """Writes the shaping approval of a face's current build, `ABSENT` for a face no shaping requirement reads."""
        started = time.monotonic_ns()
        return (
            self._staged(face) if any(isinstance(requirement, Expectations) for requirement in requirements(face)) else Error(Fault.of(Reason.ABSENT, face.postscript, member="shaping requirement"))
        ).bind(
            lambda done: (
                read(done.path)
                .bind(Binary.of)
                .bind(lambda binary: committed(self.declaration.approved(face), Expected.of(binary, self.texts).encoded))
                .map(lambda _: Report(face=face.postscript, duration=_elapsed(started), hash=done.stamp.hash))
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DIGESTS]


def _elapsed(started: int, /) -> timedelta:
    return timedelta(microseconds=(time.monotonic_ns() - started) // 1_000)


def _hashed(data: bytes, /) -> str:
    return hashlib.sha256(data).hexdigest()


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


def _published(destination: Path, done: _Built, /) -> Outcome[Report]:
    started = time.monotonic_ns()
    target = destination / done.path.name
    return (
        read(done.path)
        .filter_with(lambda data: _hashed(data) == done.stamp.hash, lambda _: Fault.of(Reason.ABSENT, done.face.postscript, member="verified build"))
        .bind(lambda data: paired(committed(target, data), committed(target.with_suffix(".woff2"), compressed(data))))
        .map(lambda _: Report(face=done.face.postscript, duration=_elapsed(started), hash=done.stamp.hash))
    )


async def _across[T, R](step: Callable[[T], R], items: Iterable[T], /) -> list[R]:
    """Runs one step per item across worker processes, its results in item order."""
    return await amap(partial(to_process.run_sync, step), items)
