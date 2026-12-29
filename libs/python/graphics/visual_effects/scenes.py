"""Scenes of effects in real units: solvers that change over time and layers drawn over one another, read from a document and played."""

from bisect import bisect_right
from collections.abc import Callable, Iterable, Iterator, Mapping
import ctypes
import dataclasses
from enum import auto, StrEnum
from functools import cached_property, partial, reduce
from itertools import accumulate, chain, count, pairwise, starmap
import math
from pathlib import Path
import re
from typing import Annotated, Final, final, Self

from expression import Error, Ok
from expression.collections import Map
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.library import Progress
from rasm.bindings.metal import Buffer, Texture, Volume
from rasm.bindings.values import Records
from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, Faults, keyed, named, Outcome, present, Reason
from rasm.records.fields import Count, NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped, reachable
from rasm.solvers.simulations import Frame, solver_kinds, SolverLibrary
from rasm.solvers.timelines import SolverReference, SolverSettings, Timeline
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Catalog, Input, Operation, Result, Stream

# --- [VALUES] ---------------------------------------------------------------------------

_FRAME_TOLERANCE: Final = 1.0 / 256.0
_STEP: Final = re.compile(r"\w+")
_UNREAD: Final = Texture(native=0, backing=None, shape=(), read=lambda: numpy.empty(0, numpy.float32))

# --- [TYPES] ----------------------------------------------------------------------------

# --- [NODES]


class Interpolation(StrEnum):
    """How a value goes from one keyframe to the next. Names and records hold until the next in every case."""

    LINEAR = auto()
    SMOOTH = auto()
    CONSTANT = auto()

    def share(self, passed: float, /) -> float:
        """Returns how much of the next value shows once a share of the time has passed."""
        match self:
            case Interpolation.LINEAR:
                return passed
            case Interpolation.SMOOTH:
                return passed * passed * (3.0 - 2.0 * passed)
            case Interpolation.CONSTANT:
                return 0.0


class Extrapolation(StrEnum):
    """What a value does before its first keyframe and after its last: it holds, or goes on at the pace of the two nearest."""

    CONSTANT = auto()
    LINEAR = auto()


class Curve(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A value over time, as keyframes of seconds and what the value is there."""

    keyframes: Annotated[tuple[tuple[float, object], ...], msgspec.Meta(min_length=1)]
    interpolation: Interpolation = Interpolation.LINEAR
    extrapolation: Extrapolation = Extrapolation.CONSTANT

    def __post_init__(self) -> None:
        """Holds the keyframes in the order of their times."""
        if any(start >= end for (start, _), (end, _) in pairwise(self.keyframes)):
            raise ValueError("Keyframes need rising times")

    def at(self, time: float, /) -> object:
        """Returns the value at a time."""
        last, index = len(self.keyframes) - 1, bisect_right(self.keyframes, time, key=lambda keyframe: keyframe[0])
        beyond = index in {0, last + 1}
        if beyond and (self.extrapolation is Extrapolation.CONSTANT or not last):
            return self.keyframes[min(index, last)][1]
        (start, before), (end, after) = self.keyframes[(first := min(max(index, 1), last)) - 1], self.keyframes[first]
        passed = (time - start) / (end - start)
        return _mixed(before, after, passed if beyond else self.interpolation.share(passed))


@final
class FileReference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """An image or volume file. Relative paths start in the scene folder."""

    file: str


@final
class SolverField(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A named field of a solver at the time of the frame."""

    solver: str
    field: str


@final
class LayerOutput(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A picture of an earlier layer."""

    layer: str
    output: str = "picture"


@final
class SuppliedImage(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """An image supplied by name and time through the `supplied` callback of `Playback.at`."""

    supplied: str


@final
class SolverSprites(msgspec.Struct, frozen=True, forbid_unknown_fields=True, eq=False):
    """Particles of a solver as the sprites a layer draws, seen by the `view` of its record. Each leaves a streak as long as its way while the shutter was open.

    Drawing-layer `focus` sets blur by depth and `bokeh` shapes the aperture.

    - `looks`: How those of each source look, the last for all sources that follow
    - `shutter`: Seconds the picture is exposed, up to its own time
    - `sight`: What lights them, by the members of the record their solver draws with, as `sun` and `dome`
    - `fields`: Fields the looks follow by name
    - `inputs`: Pictures and volumes they are drawn from by role, as the `fluence` in the haze that dust hangs in
    """

    solver: str
    looks: Annotated[tuple[object, ...], msgspec.Meta(min_length=1)]
    shutter: NonNegative = 0.0
    sight: Mapping[str, object] = {}
    fields: Mapping[str, object] = {}
    inputs: Mapping[str, object] = {}

    def at(self, seen: Mapping[str, object], state: "SolverState", time: float, size: tuple[int, int], held: Callable[["SceneReference"], object], supply: Callable[[object], Input], /) -> Operation:
        """States what makes the sprites from a state of the solver, as the view of a layer stands when the shutter closes and stood when it opened."""
        closed, opened = (_resolved({name: value for name, value in seen.items() if name in {"view", "froxels"}}, moment, held) for moment in (time, time - self.shutter))
        sight = {**state.sight, **closed, "opened": opened.get("view"), "shutter": self.shutter, **self.sight}
        record = _resolved({"capacity": state.capacity, "time": state.time, "looks": self.looks, "fields": self.fields, "sight": sight}, time, held)
        return Operation(name=state.operation, record=record, size=size, inputs={**state.buffers, **_given(self.inputs, supply)}, outputs=("sprites",))


type SceneReference = FileReference | SolverField | SolverSprites | LayerOutput | SuppliedImage | SolverReference


class SolverState(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Solver buffers and view settings used to draw sprites at a particular simulation time."""

    operation: str
    buffers: Mapping[str, Input]
    capacity: object
    time: float
    sight: Mapping[str, object]


class _Blank(msgspec.Struct, frozen=True, eq=False):
    """What stands for a texture, a field or a solver while a scene is checked on a machine that has none."""

    native: object = None


# --- [DOCUMENT]


class Layer(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """One operation over the layers before it.

    `scene` among its inputs is the picture of the layer before, unless it names another or is `None` for nothing. A film, whose
    record holds the `gauge` it runs on, reads its inputs as they were when the frame in its gate was taken. A layer whose record
    states the `interval` since the picture before, as a tape does, sees every picture of the scene in turn under a film as well.
    In a point gradient, `background.streak` takes [right, down] in short sides. Its length adds in quadrature to the radius
    set by `falloff`. Follow both lanes of a picture or stroke field with `{"field": "direction", "lane": "each"}`.
    Declare `direction` under `record.fields`. For a picture, `picture.texture` counts from one in `inputs.followed`.
    `record` can be `{"layer": ...}`, the one of an earlier layer. `outputs` hands more back than the last picture, and
    needs a `name` to hand it back under. Layers without outputs that state the same are drawn once. What an operation
    keeps from picture to picture, as drops on a pane, goes on while the scene is drawn forward.
    """

    operation: str
    name: str = ""
    record: Mapping[str, object] = msgspec.field(default_factory=dict)
    inputs: Mapping[str, object] = msgspec.field(default_factory=dict)
    outputs: tuple[str, ...] = ()
    format: str = "rgba16_float"

    @property
    def picture(self) -> str:
        """Output the next layer is drawn over, the first of `outputs` where a picture is what the operation takes, as a codec or a press does."""
        return self.outputs[0] if self.outputs and "picture" in self.inputs else "picture"

    @property
    def references(self) -> Iterator["SceneReference"]:
        """Everything it names outside its own numbers, once a scene has read it."""
        return chain(_references(self.record), _references(self.inputs))

    def at(
        self, time: float, size: tuple[int, int], held: Callable[["SceneReference"], object], supply: Callable[[object], Input], states: Mapping[str, SolverState], /, *, stream: Stream | None = None
    ) -> Operation:
        """States its operation at a time, with what `held` gives in place of a reference in its record, `supply` in its inputs and `states` for the sprites of a solver, whose count and room it takes."""
        state = next((states[value.solver] for value in self.inputs.values() if isinstance(value, SolverSprites)), None)
        room: Mapping[str, object] = {} if state is None else {"capacity": state.capacity}
        count: Mapping[str, Input] = dict[str, Input]() if state is None else {"count": state.buffers["store"]}

        def given(value: object, /) -> Input:
            return value.at(self.record, states[value.solver], time, size, held, supply).result("sprites") if isinstance(value, SolverSprites) else supply(value)

        record, inputs = _resolved({**room, **self.record}, time, held), {**count, **_given(self.inputs, given)}
        return Operation(name=self.operation, record=record, size=size, inputs=inputs, outputs=self.outputs or ("picture",), format=self.format, stream=stream)


class Document(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """What a scene file states.

    A curve can stand for any value, `{"keyframes": [[0, 1.2], [4, 3]], "interpolation": "smooth"}`. A file, a field of a solver,
    another solver, a picture of a layer and one the caller hands over are named as `{"file": ...}`, `{"solver": ..., "field": ...}`, `{"solver": ...}`,
    `{"layer": ...}` and `{"supplied": ...}`. An input takes the particles of a solver as `{"solver": ..., "looks": [...], "shutter": ...}`.

    - `solvers`: Each a `kind` and the records that make and drive it
    - `rate`: Pictures in a second
    - `frame`: Seconds between two states of the solvers, those between two pictures if left out
    - `history`: Bytes kept of earlier states, which a scene needs whose solvers are seen through a film and beside it
    """

    size: tuple[Count, Count]
    layers: tuple[Layer, ...] = ()
    solvers: Mapping[str, Mapping[str, object]] = msgspec.field(default_factory=dict)
    rate: Positive = 24.0
    seconds: NonNegative = 0.0
    frame: Positive | None = None
    history: Annotated[int, msgspec.Meta(ge=0)] = 1 << 30

    @property
    def step(self) -> float:
        """Seconds between two states of the solvers."""
        return self.frame or 1.0 / self.rate


class SceneStage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Layers evaluated at the same time, grouped by the film layers that sample them.

    - `references`: What they and the films over them read at it
    - `seen`: What of that the films over them read
    - `outputs`: Roles of each layer whose pictures leave the stage, for a film or the caller
    - `shared`: Pictures that leave it and are read in it as well
    - `goes_on`: Whether one of them is drawn from the picture before, so that none of the scene may be left out
    """

    layers: tuple[Layer, ...]
    references: tuple[SceneReference, ...]
    seen: tuple[SceneReference, ...]
    outputs: Mapping[str, tuple[str, ...]]
    shared: frozenset[LayerOutput]
    goes_on: bool


class Scene(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A checked scene, whose curves and references have been read, every layer with a name and the `scene` it is drawn over.

    `folder` is where the paths of the document start.
    """

    document: Document
    folder: Path
    catalog: Catalog
    solving: Records | None
    layers: tuple[Layer, ...]
    solvers: Mapping[str, Mapping[str, object]]

    @classmethod
    def read(cls, source: Path | str | Mapping[str, object], catalog: Catalog, solving: Records | None = None, /, *, folder: Path | None = None) -> Outcome[Self]:
        """Reads a scene and checks every value of it, on a machine that need not draw it.

        Args:
            source: Path to a scene file, JSON text, or a mapping in the same form.
            catalog: Operations its layers draw with, those of an opened library or of its listing alone.
            solving: Records of its solvers, read from the same places. A scene without solvers needs none.
            folder: Where its paths start, the folder of the file or the present one if left out.

        Returns:
            Scene, or every fault it holds: each name nothing has with those nearest to it, each value outside its limits and each file that is missing, by its place.
        """
        decode = msgspec.json.Decoder(Document).decode
        match source:
            case Path():
                stated = RecordFile(path=source, decoder=decode).read()
            case str():
                stated = catch(decode, exception=msgspec.DecodeError)(source).map_error(partial(Fault.of, Reason.INVALID, "scene"))
            case _:
                stated = converted_value(Document, "scene", source)
        start, known = folder or (source.parent if isinstance(source, Path) else Path()), catalog if solving is None else catalog.joined(solving)

        def drawn(layers: tuple[Layer, ...], index: int, layer: Layer, before: Mapping[str, Layer], /) -> Outcome[Layer]:
            place = f"layers[{index}]"
            below = {"scene": LayerOutput(layer=layers[index - 1].name or f"layers[{index - 1}]", output=layers[index - 1].picture)} if index and "scene" in known.roles(layer.operation) else {}
            inputs = _members(layer.inputs, f"{place}.inputs", _supplied).map(lambda inputs: {**below, **inputs})
            match layer.record:
                case {"layer": str(name)}:
                    stated = named(place, name, before).map(lambda earlier: earlier.record)
                case own:
                    stated = Ok(own)
            return combined(stated.bind(lambda record: _members(record, place)), inputs).map(
                lambda record, inputs: msgspec.structs.replace(layer, name=layer.name or place, record=record, inputs=inputs)
            )

        def parsed(document: Document, /) -> Outcome[Self]:
            layers = accumulated(starmap(partial(drawn, document.layers), _layers(document.layers)))
            solvers = keyed((name, _members(records, f"solvers.{name}")) for name, records in document.solvers.items())
            return combined(layers, solvers).map(lambda layers, solvers: cls(document=document, folder=start, catalog=known, solving=solving, layers=layers, solvers=solvers))

        return stated.bind(parsed).bind(lambda scene: _checked(scene).map(lambda _: scene))

    def edited(self, changes: Mapping[str, object], /) -> Outcome[Self]:
        """Returns the scene with other values at places, all of them or none.

        Args:
            changes: Values by place, as `solvers.fire.scene.fluid.wind` or `layers[0].record.volumes[0].amount`. `None` takes away what stands there, and a place one past the end of a list adds to it.
        """
        return edited_document(msgspec.to_builtins(self.document), changes).bind(lambda held: type(self).read(held, self.catalog, self.solving, folder=self.folder))

    @property
    def text(self) -> str:
        """The document as text a person can edit."""
        return msgspec.json.format(msgspec.json.encode(self.document), indent=4).decode()

    @property
    def times(self) -> tuple[float, ...]:
        """Seconds of each picture, one at the start where the scene has no length."""
        return tuple(index / self.document.rate for index in range(max(round(self.document.seconds * self.document.rate), 1)))

    @property
    def references(self) -> tuple[SceneReference, ...]:
        """Everything outside itself or its own numbers the scene names, in the order it names them."""
        drawn, solved = (layer.references for layer in self.layers), map(_references, self.solvers.values())
        return tuple(dict.fromkeys(chain.from_iterable(chain(drawn, solved))))

    @property
    def files(self) -> tuple[Path, ...]:
        """Files the scene reads, each once."""
        return tuple(dict.fromkeys(self.folder / held.file for held in self.references if isinstance(held, FileReference)))

    # --- [STAGES]

    @cached_property
    def films(self) -> Mapping[str, int]:
        """Layers that run a film through a gate by name, each with the number of the first whose film runs as its own does."""
        clocks = {index: _clock(layer) for index, layer in enumerate(self.layers) if "gauge" in self.catalog.members(layer.operation)}
        return {self.layers[index].name: next(first for first, other in clocks.items() if other == clock) for index, clock in clocks.items()}

    @cached_property
    def stages(self) -> Mapping[tuple[int, ...], SceneStage]:
        """What is drawn at one moment, by the films it is seen through, the nearest first. A layer seen through a film and beside it is drawn at both moments."""
        layers, caller = {layer.name: layer for layer in self.layers}, tuple[int, ...]()
        inputs = {name: tuple(_references(layer.inputs)) for name, layer in layers.items()}

        def through(films: tuple[int, ...], name: str, /) -> tuple[int, ...]:
            return (*films, self.films[name]) if name in self.films else films

        def behind(place: tuple[tuple[int, ...], str], /) -> Iterator[tuple[tuple[int, ...], str]]:
            return ((through(*place), held.layer) for held in inputs[place[1]] if isinstance(held, LayerOutput))

        shown = tuple((caller, layer.name) for layer in self.layers if layer.outputs or layer is self.layers[-1])
        read = {name for place in reachable(shown, behind) for _, name in behind(place)}
        places = tuple(reachable((place for place in shown if place[1] not in read), behind))
        drawn = grouped(places)
        seen = grouped((through(films, name), held) for films, name in places if name in self.films for held in inputs[name])
        own = grouped((films, held) for films, name in places for held in chain(_references(layers[name].record), () if name in self.films else inputs[name]))

        def stage(films: tuple[int, ...], /) -> SceneStage:
            within = tuple(layer for layer in self.layers if layer.name in drawn.get(films, ()))
            inside, outside = own.get(films, ()), seen.get(films, ())
            stated = ((layer.name, role) for layer in within for role in layer.outputs or ("picture",) * (layer is self.layers[-1]))
            wanted = ((held.layer, held.output) for held in outside if isinstance(held, LayerOutput))
            outputs = grouped(dict.fromkeys(chain(stated, wanted)))
            shared = frozenset(held for held in inside if isinstance(held, LayerOutput) and held.output in outputs.get(held.layer, ()))
            goes_on = any(isinstance(value, Mapping) and "interval" in value for layer in within for value in _walk(layer.record))
            return SceneStage(layers=within, references=tuple(dict.fromkeys((*inside, *outside))), seen=outside, outputs=outputs, shared=shared, goes_on=goes_on)

        return {films: stage(films) for films in dict.fromkeys((caller, *drawn, *seen))}

    def taken(self, film: int, time: float, /) -> Outcome[float]:
        """Answers when the frame was taken that a film shows at a time, by the count of the library, which has a frame in the gate from 1/256 of its length before it is due."""
        layer = self.layers[film]

        def shown(record: ctypes.Structure, /) -> float:
            rate, seconds = abs(record.gauge.rate), record.seconds
            start, length = (record.stop.contents.start, record.stop.contents.length) if record.stop else (math.inf, 0.0)
            run = seconds - min(max(seconds - start, 0.0), length or math.inf)
            return float(time - seconds + (math.floor(run * rate + _FRAME_TOLERANCE) / rate if rate else run))

        return self.catalog.record(layer.operation, _resolved(_clock(layer), time, lambda _: _Blank()), layer.name).map(shown)

    # --- [DRAWING]

    def play(self, effects: EffectLibrary, solvers: SolverLibrary | None, read: Callable[[Path], Outcome["NDArray[numpy.generic[object]]"]], /) -> Outcome["Playback"]:
        """Opens the scene for drawing.

        Args:
            effects: Library its layers draw with.
            solvers: Library its solvers run in, on the same queue.
            read: Reads a file of the scene as rows, columns and lanes in scene light, or as a volume with slices first.

        Returns:
            Playback at no time yet, or a fault for each file that cannot be read.
        """
        if self.solvers and solvers is None:
            return Error(Fault.of(Reason.UNMET, "scene", member="library of solvers"))

        def opened(effects: EffectLibrary, /) -> Outcome[Playback]:
            playback = Playback(scene=self, effects=effects, solvers=solvers, read=read)
            return playback.edit(self).map(lambda _: playback)

        joined: Outcome[EffectLibrary] = Ok(effects) if solvers is None else effects.joined(solvers)
        return joined.bind(opened)

    def state(self, solver: str, time: float, reached: float, buffers: Mapping[str, Input], /) -> Outcome[SolverState]:
        """States what makes sprites of a solver at a time from the buffers of a state it reached then or first after, by the operation whose roles bear their names."""
        makers = (name for name in self.catalog.operations if "store" in buffers and {*buffers, "sprites"} <= self.catalog.roles(name).keys())
        sight = {"domain": _box(self.solvers, solver), "interval": self.document.step, "ahead": max(reached - time, 0.0)}
        return present(solver, "sprites", next(makers, None)).map(lambda maker: SolverState(operation=maker, buffers=buffers, capacity=self.solvers[solver].get("capacity"), time=reached, sight=sight))


class _Drawn(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A stage as it was drawn last: its moment, the pictures that left it for a film, and what its operations keep."""

    moment: float
    pictures: Mapping[SceneReference, Texture]
    streams: tuple[Stream, ...]


@dataclasses.dataclass(slots=True, kw_only=True, eq=False)
class Playback:
    """A scene being drawn. One thread uses it at a time."""

    scene: Scene
    effects: EffectLibrary
    solvers: SolverLibrary | None
    read: Callable[[Path], Outcome["NDArray[numpy.generic[object]]"]]
    _pictures: Mapping[Path, Texture] = dataclasses.field(default_factory=dict, init=False)
    _targets: Mapping[tuple[tuple[int, ...], LayerOutput], Texture] = dataclasses.field(default_factory=dict, init=False)
    _drawn: Mapping[tuple[int, ...], _Drawn] = dataclasses.field(default_factory=dict, init=False)
    _timeline: Timeline | None = dataclasses.field(default=None, init=False)

    def at(
        self, time: float, /, *, supplied: Callable[[str, float], Outcome[Texture]] | None = None, pace: Mapping[str, float] | None = None, progress: Progress | None = None
    ) -> Outcome[Mapping[str, Texture]]:
        """Draws the scene at a time, earlier or later than the last, and what a film shows as it stood when the frame in the gate was taken.

        Layers under a film that stands still are not drawn again. Going back starts what operations keep from picture to picture anew.

        Args:
            time: Seconds since the start.
            supplied: Answers a picture the scene names as `{"supplied": ...}`, of its size, by its name and the moment in seconds it is seen at, the same for each moment.
            pace: Share of the GPU and longest command, by the members of `scheduling_pace`.
            progress: Reads how far each part has come and stops it.

        Returns:
            Outputs of the last layer by role, and as `<layer>.<role>` those of every layer that states some or is seen by a film, or the fault of the part that failed.
        """

        def shown(_: None, /) -> Mapping[str, Texture]:
            pictures = {held: texture for stage in self._drawn.values() for held, texture in stage.pictures.items() if isinstance(held, LayerOutput)}
            last = {held.output: texture for layer in self.scene.layers[-1:] for held, texture in pictures.items() if held.layer == layer.name}
            self._drawn = {films: stage if films else msgspec.structs.replace(stage, pictures={}) for films, stage in self._drawn.items()}
            return {**{f"{held.layer}.{held.output}": texture for held, texture in pictures.items()}, **last}

        return self._stage((), time, supplied or _unsupplied, pace, progress).map(shown)

    def field(self, time: float, held: SolverField, /, *, pace: Mapping[str, float] | None = None, progress: Progress | None = None) -> Outcome[Volume]:
        """Reads a quantity of a solver at a time, drawing nothing."""
        timeline = self._timeline
        if timeline is None:
            return Error(Fault.of(Reason.ABSENT, "scene", member=held.solver))
        return timeline.at(time, pace=pace, progress=progress).bind(lambda frame: self._field(frame, held))

    def edit(self, scene: Scene, /) -> Outcome[None]:
        """Plays another version of the scene from here on, solving again only from the first frame its solvers differ at."""
        columns, rows = scene.document.size

        def read(path: Path, /) -> Outcome[Texture]:
            held = self._pictures.get(path)
            return self.read(path).bind(self.effects.queue.upload) if held is None else Ok(held)

        def changed(pictures: dict[Path, Texture], targets: dict[tuple[tuple[int, ...], LayerOutput], Texture], /) -> Outcome[None]:
            followed = self._follow(scene, pictures)
            if followed.is_ok():
                self.scene, self._pictures, self._targets, self._drawn = scene, pictures, targets, {}
            return followed

        pictures = keyed((path, read(path)) for path in scene.files)
        targets = keyed(((films, output), self.effects.queue.create((rows, columns, 4))) for films, stage in scene.stages.items() for output in stage.shared)
        return combined(pictures, targets).bind(changed)

    # --- [STEPS]

    def _follow(self, scene: Scene, pictures: Mapping[Path, Texture], /) -> Outcome[None]:
        """Gives the solvers what drives them in a scene, or starts them where they never ran or run on another clock."""
        solvers, solving = self.solvers, scene.solving
        if solvers is None or solving is None or not scene.solvers:
            self._timeline = None
            return Ok(None)

        def resolve(reference: SceneReference, /) -> object:
            return pictures[scene.folder / reference.file] if isinstance(reference, FileReference) else reference

        def driven(name: str, names: frozenset[str], time: float, /) -> Mapping[str, object]:
            return _resolved({key: value for key, value in scene.solvers[name].items() if key in names}, time, resolve)

        def settings(name: str, /) -> SolverSettings:
            kind = str(scene.solvers[name]["kind"])
            edits = frozenset(argument.name for argument in solving.listing.interface.functions[f"simulation_{kind}_edit"].parameters)
            return SolverSettings(kind=kind, made=driven(name, frozenset(scene.solvers[name]) - edits - {"kind"}, 0.0), driven=partial(driven, name, edits))

        held = {name: settings(name) for name in scene.solvers}
        timeline = self._timeline
        if timeline is not None and timeline.frame == scene.document.step and timeline.history == scene.document.history:
            return timeline.edit(held)
        self._timeline = Timeline(library=solvers, frame=scene.document.step, history=scene.document.history, settings=held)
        return Ok(None)

    def _field(self, frame: Frame | None, held: SolverField, /) -> Outcome[Volume]:
        timeline = self._timeline
        if frame is None or timeline is None:
            return Error(Fault.of(Reason.ABSENT, "scene", member=held.solver))
        return named("solvers", held.solver, timeline.solvers).bind(lambda solver: frame.field(solver, held.field))

    def _state(self, frame: Frame | None, solver: str, time: float, /) -> Outcome[SolverState]:
        """Reads what makes sprites of a solver at a time from the state in a frame."""
        timeline = self._timeline
        if frame is None or timeline is None:
            return Error(Fault.of(Reason.ABSENT, "scene", member=solver))
        read = named("solvers", solver, timeline.solvers).bind(lambda held: frame.read(held, "buffers"))
        return read.bind(lambda held: self.scene.state(solver, time, frame.time, {name: value for name, value in held.items() if isinstance(value, Buffer)}))

    def _frame(self, stage: SceneStage, moment: float, pace: Mapping[str, float] | None, progress: Progress | None, /) -> Outcome[Frame | None]:
        """Brings the solvers a stage reads to its moment. Particles are drawn from the first state at or after it, which holds all that flew in the exposure before it."""
        timeline, kinds = self._timeline, {type(held) for held in stage.references}
        if timeline is None or not kinds & {SolverField, SolverSprites}:
            return Ok(None)
        reached = math.ceil(moment / timeline.frame - _FRAME_TOLERANCE) * timeline.frame if SolverSprites in kinds else moment
        return timeline.at(reached, pace=pace, progress=progress)

    def _stage(self, films: tuple[int, ...], moment: float, supplied: Callable[[str, float], Outcome[Texture]], pace: Mapping[str, float] | None, progress: Progress | None, /) -> Outcome[None]:
        """Draws the layers seen through some films as they stood at a moment, those that go on from picture to picture through each of the scene since the last."""
        stage, before, rate = self.scene.stages[films], self._drawn.get(films), self.scene.document.rate
        last, picture = -math.inf if before is None else before.moment, math.floor(moment * rate + _FRAME_TOLERANCE)
        since = picture if before is None or last > picture / rate else round(last * rate) + 1
        moments = (index / rate for index in range(since, picture + 1)) if films and stage.goes_on else (moment,) * (not films or moment != last)
        return completed(self._pictured(films, held, supplied, pace, progress) for held in moments).map(lambda _: None)

    def _pictured(self, films: tuple[int, ...], moment: float, supplied: Callable[[str, float], Outcome[Texture]], pace: Mapping[str, float] | None, progress: Progress | None, /) -> Outcome[None]:
        """Draws one stage at a moment, after those its own films show."""
        stage, before = self.scene.stages[films], self._drawn.get(films)
        under = completed(
            self.scene.taken(path[-1], moment).bind(lambda taken, path=path: self._stage(path, taken, supplied, pace, progress)) for path in self.scene.stages if path and path[:-1] == films
        )

        def read(frame: Frame | None, /) -> Outcome[None]:
            fields = keyed((held, self._field(frame, held)) for held in stage.references if isinstance(held, SolverField))
            pictures = keyed((held, supplied(held.supplied, moment)) for held in stage.references if isinstance(held, SuppliedImage))
            states = keyed((held.solver, self._state(frame, held.solver, moment)) for held in stage.references if isinstance(held, SolverSprites))
            streams = Ok(before.streams) if before is not None and moment >= before.moment else accumulated(self.effects.create_stream() for _ in stage.layers)
            return combined(fields, pictures, states, streams).bind(drawn)

        def drawn(fields: Mapping[SolverField, Volume], pictures: Mapping[SuppliedImage, Texture], states: Mapping[str, SolverState], streams: tuple[Stream, ...], /) -> Outcome[None]:
            files = {held: self._pictures[self.scene.folder / held.file] for held in stage.references if isinstance(held, FileReference)}
            sources: Mapping[SceneReference, Texture] = {**files, **pictures, **{held: volume.texture for held, volume in fields.items()}}
            operations = self._operations(films, moment, sources, {**sources, **fields}, states, streams)

            def left(textures: tuple[Mapping[str, Texture], ...], /) -> None:
                outputs = {LayerOutput(layer=name, output=role): texture for name, held in zip(stage.outputs, textures, strict=True) for role, texture in held.items()}
                seen = {held: sources[held] for held in stage.seen if held in sources}
                self._drawn = {**self._drawn, films: _Drawn(moment=moment, pictures={**seen, **outputs}, streams=streams)}

            nothing: Outcome[tuple[Mapping[str, Texture], ...]] = Ok[tuple[Mapping[str, Texture], ...]](())
            return (self.effects.draw(*map(operations.__getitem__, stage.outputs), pace=pace, progress=progress) if stage.outputs else nothing).map(left)

        return under.bind(lambda _: self._frame(stage, moment, pace, progress)).bind(read)

    def _operations(
        self,
        films: tuple[int, ...],
        moment: float,
        sources: Mapping[SceneReference, Texture],
        known: Mapping[SceneReference, object],
        states: Mapping[str, SolverState],
        streams: tuple[Stream, ...],
        /,
    ) -> Mapping[str, Operation]:
        """States the layers of a stage by name, each over those before it and a film over the stage it shows."""
        stage, size = self.scene.stages[films], self.scene.document.size

        def over(drawn: Mapping[str, Operation], row: tuple[Layer, Stream], /) -> Mapping[str, Operation]:
            layer, stream = row
            film = self.scene.films.get(layer.name)

            def supply(reference: object, /) -> Input:
                match reference:
                    case LayerOutput(layer=name, output=role) if film is None:
                        return drawn[name].result(role)
                    case FileReference() | SolverField() | LayerOutput() | SuppliedImage():
                        return (sources if film is None else self._drawn[*films, film].pictures)[reference]
                    case _:
                        raise LookupError(reference)

            stated = layer.at(moment, size, lambda reference: known.get(reference, reference), supply, states, stream=stream)
            targets = {held.output: texture for (path, held), texture in self._targets.items() if path == films and held.layer == layer.name}
            operation = msgspec.structs.replace(stated, targets=targets, outputs=stage.outputs.get(layer.name, stated.outputs))
            alike = (made for name, made in drawn.items() if not {name, layer.name} & stage.outputs.keys() and _alike(made, operation))
            return {**drawn, layer.name: next(alike, operation)}

        nothing: Mapping[str, Operation] = dict[str, Operation]()
        return reduce(over, zip(stage.layers, streams, strict=True), nothing)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def _layers(layers: tuple[Layer, ...], /) -> Iterator[tuple[int, Layer, Mapping[str, Layer]]]:
    """Pairs each layer with a persistent index of the layers preceding it."""
    empty: Map[str, Layer] = Map()
    earlier = accumulate(layers, lambda index, layer: index.add(layer.name, layer), initial=empty)
    return zip(count(), layers, earlier, strict=False)


def _parsed(value: object, place: str, /) -> Outcome[object]:
    """Reads the curves and references inside a value."""
    match value:
        case {"keyframes": _}:
            return converted_value(Curve, place, value).bind(
                lambda curve: accumulated(_parsed(held, f"{place}.keyframes[{index}]").map(lambda held, time=time: (time, held)) for index, (time, held) in enumerate(curve.keyframes)).map(
                    lambda keyframes: msgspec.structs.replace(curve, keyframes=keyframes)
                )
            )
        case {"file": str()}:
            return converted_value(FileReference, place, value)
        case {"layer": str()}:
            return converted_value(LayerOutput, place, value)
        case {"solver": str(), "field": _}:
            return converted_value(SolverField, place, value)
        case {"solver": str(), "looks": _}:
            return converted_value(SolverSprites, place, value).bind(partial(_sprites, place))
        case {"solver": str()}:
            return converted_value(SolverReference, place, value)
        case {"supplied": str()}:
            return converted_value(SuppliedImage, place, value)
        case Mapping():
            return _members({str(name): held for name, held in value.items()}, place)
        case list() | tuple():
            return accumulated(_parsed(held, f"{place}[{index}]") for index, held in enumerate(value))
        case _:
            return Ok(value)


def _members(values: Mapping[str, object], place: str, read: Callable[[object, str], Outcome[object]] = _parsed, /) -> Outcome[dict[str, object]]:
    return keyed((name, read(held, f"{place}.{name}")) for name, held in values.items())


def _sprites(place: str, stated: SolverSprites, /) -> Outcome[SolverSprites]:
    """Reads the curves and references inside what the sprites of a solver are stated by."""
    looks = accumulated(_parsed(look, f"{place}.looks[{index}]") for index, look in enumerate(stated.looks))
    read = combined(looks, _members(stated.sight, f"{place}.sight"), _members(stated.fields, f"{place}.fields"), _members(stated.inputs, f"{place}.inputs", _supplied))
    return read.map(lambda looks, sight, fields, inputs: msgspec.structs.replace(stated, looks=looks, sight=sight, fields=fields, inputs=inputs))


def _supplied(value: object, place: str, /) -> Outcome["SceneReference | tuple[SceneReference, ...] | None"]:
    """Reads what a layer takes for a role, which is a reference, a list of them or nothing."""

    def reference(held: object, /) -> Outcome[SceneReference]:
        found = isinstance(held, FileReference | SolverField | SolverSprites | LayerOutput | SuppliedImage)
        return Ok(held) if found else Error(Fault.of(Reason.OUTSIDE, place, held, member="a file, a field or the particles of a solver, a layer or a supplied picture"))

    parsed = _parsed(value, place)
    return parsed.bind(lambda held: Ok(None) if held is None else accumulated(map(reference, held)) if isinstance(held, tuple) else reference(held))


def edited_document(document: object, changes: Mapping[str, object], /) -> Outcome[dict[str, object]]:
    """Applies the path edits accepted by `Scene.edited` to a document before loading the scene. A value of `None` deletes the entry."""
    held: Outcome[object] = Ok(document)
    for place, change in changes.items():
        edit = catch(_with, exception=ValueError)
        held = held.bind(lambda value, place=place, change=change: edit(value, tuple(_STEP.findall(place)), change).map_error(partial(Fault.of, Reason.INVALID, place)))
    return held.bind(partial(converted_value, dict[str, object], "scene"))


def _with(value: object, steps: tuple[str, ...], change: object, /) -> object:
    """Returns a document with another value at a place, or without one where the change is `None`."""
    if not steps:
        return change
    step, rest = steps[0], steps[1:]
    if isinstance(value, list | tuple):
        index = int(step)
        held = _with(value[index] if index < len(value) else {}, rest, change)
        return (*value[:index], *(() if held is None else (held,)), *value[index + 1 :])
    members = {str(name): held for name, held in value.items()} if isinstance(value, Mapping) else {}
    held = _with(members.pop(step, {}), rest, change)
    return members if held is None else {**members, step: held}


# --- [CHECKING]


def _checked(scene: Scene, /) -> Outcome[object]:
    """Reads every record at each of its keyframes with nothing behind its references."""
    solving = scene.solving
    kinds = {} if solving is None else solver_kinds(solving)
    library = "library of solvers" if solving is None else "solvers"
    makers = accumulated(named(library, str(records.get("kind")), kinds).map(lambda maker, name=name: (name, maker)) for name, records in scene.solvers.items())

    def blank(reference: SceneReference, /) -> object:
        match reference:
            case SolverField():
                return _Blank(scene.catalog.records.structure("field_picture")())
            case FileReference() | SuppliedImage():
                return _Blank(0)
            case _:
                return _Blank()

    def offered(layer: Layer, output: str, /) -> Outcome[object]:
        """Finds an output among those of a layer's operation, whose own check tells of one that does not exist."""
        roles = scene.catalog.roles(layer.operation)
        return named(layer.name, output, roles) if roles else Ok(None)

    def referred(reference: SceneReference, place: str, layers: Mapping[str, Layer], /) -> Outcome[object]:
        match reference:
            case FileReference(file=file):
                return Ok(file) if (scene.folder / file).is_file() else Error(Fault.of(Reason.ABSENT, scene.folder.absolute(), member=file))
            case SolverField(solver=solver, field=field):
                return named(place, solver, scene.solvers).bind(lambda records: named(solver, field, _quantities(solving, str(records["kind"]))))
            case SolverReference(solver=solver):
                return named(place, solver, scene.solvers)
            case SolverSprites(solver=solver, shutter=shutter):
                step = scene.document.step
                late = Fault.of(Reason.OUTSIDE, f"shutter of {place}", f"{shutter:g} s", member=f"0 to {step:g} s, the time between two states of {solver}")
                return named(place, solver, scene.solvers).filter_with(lambda _: shutter <= step, lambda _: late)
            case LayerOutput(layer=layer, output=output):
                return named(place, layer, layers).bind(lambda held: offered(held, output))
            case SuppliedImage(supplied=supplied):
                return Ok(supplied)

    def drawn(index: int, layer: Layer, earlier: Mapping[str, Layer], /) -> Iterator[Outcome[object]]:
        place = f"layers[{index}]"
        if layer.name in earlier or (layer.outputs and not scene.document.layers[index].name and index < len(scene.layers) - 1):
            yield Error(Fault.of(Reason.UNMET, place, member="name of its own"))
        yield from (referred(reference, place, earlier) for reference in layer.references)
        yield from (Error(Fault.of(Reason.OUTSIDE, place, held, member=taken)) for taken, held in _misplaced(layer))
        sprites = tuple(held for held in layer.references if isinstance(held, SolverSprites))
        if sprites and "view" not in layer.record:
            yield Error(Fault.of(Reason.UNMET, place, member=f"view, through which the particles of {sprites[0].solver} are seen"))
        match keyed(
            (held.solver, referred(held, place, earlier).bind(lambda _, held=held: scene.state(held.solver, 0.0, 0.0, _blanks(solving, str(scene.solvers[held.solver].get("kind"))))))
            for held in sprites
        ):
            case Ok(states):
                stated = (layer.at(time, scene.document.size, blank, lambda _: _UNREAD, states) for time in _times((layer.record, layer.inputs)))
                yield from (scene.catalog.planned(held, place) for operation in stated for held in (*(source.operation for source in operation.sources), operation))
            case Error(faults):
                yield Error(faults)

    def solved(records_of: Records, name: str, maker: str, /) -> Iterator[Outcome[object]]:
        place, records = f"solvers.{name}", {key: value for key, value in scene.solvers[name].items() if key != "kind"}
        yield from (referred(reference, place, {}) for reference in _references(records))
        yield from (records_of.arguments(maker, _resolved(records, time, blank), place) for time in _times(records))

    def parts(makers: tuple[tuple[str, str], ...], /) -> Outcome[object]:
        solvers = () if solving is None else chain.from_iterable(solved(solving, name, maker) for name, maker in makers)
        return accumulated(chain(solvers, chain.from_iterable(starmap(drawn, _layers(scene.layers)))))

    def timed(_: object, /) -> Outcome[object]:
        solved = tuple(films for films, stage in scene.stages.items() if any(isinstance(held, SolverField | SolverSprites) for held in stage.references))
        if len(solved) < 2 or scene.document.history:
            return Ok(None)
        film = scene.layers[max(solved, key=len)[-1]].name
        return Error(Fault.of(Reason.UNMET, film, member="a `history` of the scene above 0, as the solvers seen through its film are read at another moment too"))

    return makers.bind(parts).map_error(_distinct).bind(timed)


def _distinct(faults: Faults, /) -> Faults:
    """Keeps each fault once, as a value outside a curve is as wrong at every keyframe."""
    first, *rest = {fault.message: fault for fault in faults}.values()
    return (first, *rest)


def _quantities(solving: Records | None, kind: str, /) -> Mapping[str, int]:
    """Names what a solver can be asked for, from the enumeration its reading function takes."""
    if solving is None or (signature := solving.listing.interface.functions.get(f"simulation_{kind}_field_read")) is None:
        return {}
    cases = solving.listing.interface.cases
    return next((cases[argument.type] for argument in signature.parameters if argument.type in cases), {})


def _blanks(solving: Records | None, kind: str, /) -> Mapping[str, Input]:
    """Names the buffers a state of a solver hands over, with nothing in them."""
    if solving is None or (read := solving.listing.interface.functions.get(f"simulation_{kind}_buffers_read")) is None:
        return {}
    layouts = solving.listing.interface.records
    return {member.name: _UNREAD for given in read.parameters if given.type in layouts for member in layouts[given.type].members.values() if member.record is not None}


def _box(solvers: Mapping[str, Mapping[str, object]], solver: str, /) -> object:
    """Reads the box a solver lives in, that of the fluid it follows if it follows one."""
    match solvers.get(solver):
        case {"design": {"fluid": SolverReference(solver=fluid)}} if fluid in solvers and fluid != solver:
            return _box(solvers, fluid)
        case {"domain": domain}:
            return domain
        case _:
            return None


def _misplaced(layer: Layer, /) -> Iterator[tuple[str, SceneReference]]:
    """Finds what stands where no operation can read it, each with what can stand there."""
    yield from (("a file, a field of a solver or a supplied picture in its record", held) for held in _references(layer.record) if isinstance(held, LayerOutput | SolverSprites | SolverReference))
    for sprites in (held for held in _references(layer.inputs) if isinstance(held, SolverSprites)):
        yield from (("looks and lights of particles that name nothing outside them", held) for held in _references((sprites.looks, sprites.sight, sprites.fields)))
        yield from (("pictures and volumes to draw particles from", held) for held in _references(sprites.inputs) if isinstance(held, SolverSprites))


def _alike(one: object, other: object, /) -> bool:
    """Whether two operations draw the same, so that a scene seen over several grounds is lit once."""
    match one, other:
        case Operation(), Operation():
            same = (one.name, one.format, one.targets, one.record) == (other.name, other.format, other.targets, other.record) and one.inputs.keys() == other.inputs.keys()
            return one is other or (same and all(_alike(held, other.inputs[role]) for role, held in one.inputs.items()))
        case Result(), Result():
            return one.role == other.role and _alike(one.operation, other.operation)
        case _:
            return one == other


# --- [TIME]


def _clock(layer: Layer, /) -> Mapping[str, object]:
    """Members by which a film runs through its gate."""
    return {name: value for name, value in layer.record.items() if name in {"base", "gauge", "seconds", "stop"}}


def _unsupplied(name: str, moment: float, /) -> Outcome[Texture]:
    return Error(Fault.of(Reason.ABSENT, "caller", f"The scene asks for it at {moment:g} s", member=name))


def _mixed(before: object, after: object, share: float, /) -> object:
    match before, after:
        case bool(), _:
            return before
        case (int() | float(), int() | float()):
            return before + (after - before) * share if share else before
        case (list() | tuple(), list() | tuple()) if len(before) == len(after):
            return tuple(_mixed(start, end, share) for start, end in zip(before, after, strict=True))
        case _:
            return before


def _resolved[K](value: Mapping[K, object], time: float, held: Callable[[SceneReference], object], /) -> dict[K, object]:
    """Returns a record at a time, with what each reference stands for in its place."""

    def resolved(value: object, /) -> object:
        match value:
            case Curve():
                return resolved(value.at(time))
            case FileReference() | SolverField() | LayerOutput() | SuppliedImage() | SolverReference():
                return held(value)
            case Mapping():
                return _resolved(value, time, held)
            case list() | tuple():
                return tuple(map(resolved, value))
            case _:
                return value

    return {name: resolved(member) for name, member in value.items()}


def _given(inputs: Mapping[str, object], supply: Callable[[object], Input], /) -> dict[str, Input | tuple[Input, ...]]:
    """Supplies every role that takes something."""
    return {role: tuple(map(supply, value)) if isinstance(value, tuple) else supply(value) for role, value in inputs.items() if value is not None}


def _walk(value: object, /) -> Iterator[object]:
    """Visits each value in document order, including the settings of particles and keyframes."""
    yield value
    parts: Iterable[object]
    match value:
        case SolverSprites():
            parts = value.looks, value.sight, value.fields, value.inputs
        case Curve(keyframes=keyframes):
            parts = (held for _, held in keyframes)
        case Mapping():
            parts = value.values()
        case list() | tuple():
            parts = value
        case _:
            return
    yield from chain.from_iterable(map(_walk, parts))


def _references(value: object, /) -> Iterator[SceneReference]:
    return (held for held in _walk(value) if isinstance(held, FileReference | SolverField | SolverSprites | LayerOutput | SuppliedImage | SolverReference))


def _times(value: object, /) -> frozenset[float]:
    """Times at which a value has a keyframe, and the start."""
    return frozenset(chain((0.0,), (time for held in _walk(value) if isinstance(held, Curve) for time, _ in held.keyframes)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Curve",
    "Document",
    "Extrapolation",
    "FileReference",
    "Interpolation",
    "Layer",
    "LayerOutput",
    "Playback",
    "Scene",
    "SceneReference",
    "SceneStage",
    "SolverField",
    "SolverSprites",
    "SolverState",
    "SuppliedImage",
    "edited_document",
]
