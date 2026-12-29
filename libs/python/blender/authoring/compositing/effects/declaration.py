"""What a compositor effect states: the record of its controls, how its result mixes, and what it asks of a scene."""

from abc import abstractmethod
from collections.abc import Callable, Mapping
from enum import auto, Enum, StrEnum
from functools import cached_property
import inspect
from types import MappingProxyType
from typing import Final, final, override, Self, TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, Ok, Option
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.addons.layout.items import Content
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.datablocks.animation import Keyframes, sample
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import controls, decode_controls, item_key, Part, replace_controls
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Socket, value_types
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.links import interface_sockets
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.integration import Estimate, Precision
from rasm.rasters.sampling.noise import Seed
from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier, Name, Unit
from rasm.records.names import label
from rasm.records.structs import Case
from rasm.render.compositor_effects import Enabled
from rasm.render.view_layers.passes import PassRequest

if TYPE_CHECKING:
    from rasm.compositing.effects.entries import PlacedEffect
    from rasm.compositing.effects.graphs import GraphInputs, GroupContext
    from rasm.compositing.stacks.recombination import Recombined, TermFilter

# --- [TYPES] ----------------------------------------------------------------------------

type Prepared = OpenImageIO.ImageBuf | Estimate[OpenImageIO.ImageBuf] | Stateful | Mapping[Identifier, Value] | tuple[Raster, Raster]
type Capture = Callable[[GroupContext, Expr], Outcome[Mapping[Identifier, Expr]]]


class Mix(Enum):
    """How a result mixes with the picture the effect started from."""

    INPUT = auto()
    """Associated color under the alpha of the picture."""
    OVER = auto()
    """Associated color with an alpha of its own, laid over the picture, which shows around and through it."""
    RESULT = auto()
    """Associated color with an alpha of its own, as an effect needs that reads other pixels than its own: their coverage comes with their color."""
    STRAIGHT = auto()
    """Straight color made from the same pixel, associated again under the alpha of the picture. Light at zero alpha loses what the effect adds to black."""
    REPLACE = auto()
    """No mix: the result takes the place of the picture."""


class EffectScale(StrEnum):
    """Size of the detail an effect works on, which decides whether a preview shrinks the frame or crops it at full size."""

    BROAD = auto()
    FINE = auto()


# --- [RECORDS]


class ResultOverBase(msgspec.Struct, frozen=True, kw_only=True):
    """Result with a base of its own to mix over, both in the colorspace the effect works in."""

    result: Expr
    base: Expr


class Stage(msgspec.Struct, frozen=True, kw_only=True):
    """Captured scene-linear picture and camera geometry of an effect in one view.

    `name` is the name of its scene effect, with the key of the effect after it in a layer stack, and `namespace` the owner of its groups.
    `layer` names the stack layer if there is one. `pictures` holds the other inputs the effect requested, rows top first.
    `state` is what the effect returned beside its last picture of this view in the same render, `None` before it returned any.
    """

    namespace: str
    name: str
    config: PyOpenColorIO.Config
    image: OpenImageIO.ImageBuf
    rasters: tuple[Raster, Raster]
    scene: bpy.types.Scene
    precision: Precision
    layer: str | None = None
    pictures: Mapping[Identifier, NDArray[numpy.float32]] = msgspec.field(default_factory=dict)
    state: object | None = None


@final
class Stateful(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Prepared picture of an effect that goes on from frame to frame, with the state its next frame reads from the stage."""

    image: OpenImageIO.ImageBuf
    state: object


class CompositorRecord(Case, frozen=True, kw_only=True):
    """Compositor effect whose fields are its controls, each a socket of the effect's group.

    A nested record is a panel. A field marked `Fixed` shapes the graph and takes no socket.
    """

    @property
    def requested(self) -> PassRequest | None:
        """Render passes the graph needs, of the view layer the group reads."""
        return None

    @property
    def standalone(self) -> bool:
        """Whether a picture is all the effect reads, as a strip of the sequencer has no render and no step before it."""
        return self.requested is None and not needs_preparation(self)

    @property
    def operation_space(self) -> Name | None:
        """Colorspace the graph works in, `None` for the scene's working space."""
        return None

    def duplicated(self) -> Self:
        """Returns the record a copy beside this effect takes, this one unless two effects cannot share one of its values."""
        return self

    @abstractmethod
    def graph(self, inputs: "GraphInputs", /) -> Outcome[Expr | ResultOverBase]:
        """Builds the result from the entering picture and the record's control sockets."""


class PassThrough(CompositorRecord, frozen=True, kw_only=True):
    """Effect that preserves the entering picture."""

    @override
    def graph(self, inputs: "GraphInputs", /) -> Outcome[Expr | ResultOverBase]:
        return Ok(inputs.color)


class StagedEffect(PassThrough, frozen=True, kw_only=True):
    """Effect that works on pixels or computes inputs outside the compositor before a frame renders."""

    @property
    def has_preparation(self) -> bool:
        """Whether these controls need the step outside the compositor, asked of the values a frame evaluates."""
        return True

    @property
    def capture(self) -> Capture | None:
        """Builds extra pictures from the group context and entering picture, on its grid and at its frame and view."""
        return None

    @abstractmethod
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Prepares one view, each control of this record holding the value the effect has at that frame."""


class LightTermEffect(CompositorRecord, frozen=True, kw_only=True):
    """Effect that can also work on each light term of a layer that adds a render up again."""

    @abstractmethod
    def term_filter(self, source: "Recombined", opacity: Input[Unit], luminance: NodeGroup, /) -> Outcome["TermFilter"]:
        """Builds the filter of one term, each control of this record reading its socket.

        Args:
            source: Terms the layer adds up.
            opacity: Share of the filtered terms mixed over the rendered ones.
            luminance: Group that reads the luminance of a color.

        Returns:
            The filter, which leaves the terms alone while the controls ask for something else.
        """


@final
class Entry[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, omit_defaults=True):
    """Effect with all of its values: the controls, the blend of its result, and the evaluations that run it.

    `None` for the blend or the evaluations leaves what an effect already has, and takes the effect's own for a new one.
    """

    record: Final[R]
    blend: Blend | None = None
    enables: frozenset[Enabled] | None = None
    key: str = ""

    def with_controls(self, values: Mapping[Identifier, object], /) -> Self:
        """Substitutes control values or socket expressions in both the effect and its blend."""
        if not values:
            return self
        blend = None if self.blend is None else replace_controls(self.blend, values, Entry.blend)
        return msgspec.structs.replace(self, record=replace_controls(self.record, values), blend=blend)

    def enabled(self, flag: Enabled, /) -> bool:
        """Whether the entry allows the evaluation, leaving every evaluation available when unspecified."""
        return self.enables is None or flag in self.enables

    def duplicated(self) -> Self:
        """Returns the effect as a copy beside it takes it."""
        return msgspec.structs.replace(self, record=self.record.duplicated())

    def mixed(self, share: float, /) -> Self:
        """Returns the effect at a share of its opacity."""
        blend = Blend() if self.blend is None else self.blend
        return msgspec.structs.replace(self, blend=msgspec.structs.replace(blend, opacity=min(float(stated(blend.opacity)) * share, 1.0)))


# --- [DECLARATIONS]


class DerivedInputs(msgspec.Struct, frozen=True, kw_only=True):
    """Hidden inputs written from the scene, again each time one of `reads` changes.

    `of` returns their values by key, at every frame change, and `keyframes` their keyframes, after an edit alone.
    """

    sockets: tuple[Socket, ...] = ()
    of: Callable[["PlacedEffect"], Outcome[Mapping[Identifier, Value]]] | None = None
    keyframes: Callable[["PlacedEffect"], Outcome[Mapping[Identifier, Keyframes]]] | None = None
    reads: tuple[tuple[type[BpyStruct], bpy.types.Property], ...] = ()


class FromFile(msgspec.Struct, frozen=True, kw_only=True):
    """Records built from chosen files, an effect for each.

    The file browser lists `extensions`. A file dropped on an editor adds the effect when its suffix is one of `drops`, any extension while `None`.
    """

    extensions: Callable[[], tuple[str, ...]]
    of: Callable[[str], CompositorRecord]
    drops: Callable[[], tuple[str, ...]] | None = None

    @property
    def dropped(self) -> tuple[str, ...]:
        """Suffixes the drop handler takes."""
        return (self.extensions if self.drops is None else self.drops)()


class Start(msgspec.Struct, frozen=True, kw_only=True):
    """Settings a new effect can begin at, listed and searched under a name of their own beside the effect.

    What `record` leaves at its default begins as it does for the effect itself, so a value `source` takes from the scene stays one.
    """

    name: str
    record: CompositorRecord
    synonyms: tuple[str, ...] = ()


@final
class CompositorEffect[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, dict=True):
    """Offers a record class as an effect an artist can place and edit.

    The record states the group: its sockets, panels, ranges and defaults. The rest says how the
    result mixes, where a menu lists the effect and what a search finds it by, which evaluations
    run a new one, and what it asks of the scene.
    """

    _record: type[R]
    layout: Interface | None = None
    mix: Mix = Mix.INPUT
    pointwise: bool = False
    scale: EffectScale = EffectScale.BROAD
    category: str | None = None
    synonyms: tuple[str, ...] = ()
    enables: frozenset[Enabled] = frozenset(Enabled)
    main: Identifier | tuple[object, ...] | None = None
    usual: tuple[float, float] | None = None
    derives: tuple[DerivedInputs, ...] = ()
    check: Callable[["PlacedEffect"], Outcome[None]] | None = None
    source: Callable[[bpy.types.Scene], CompositorRecord] | FromFile | None = None
    starts: tuple[Start, ...] = ()
    holds: Holds = Holds()
    rows: tuple[Content, ...] = ()
    registers: tuple[Declaration, ...] = ()

    def __post_init__(self) -> None:
        """Reads the key of the main control from its field path and its usual range from the field."""
        if isinstance(self.main, tuple):
            msgspec.structs.force_setattr(self, "main", item_key(*self.main))
        if self.usual is None and self.main is not None and (record := self.default) is not None:
            metadata = (entry for key, part in controls(record) if key == self.main for _, entries in value_types(part.annotation) for entry in reversed(entries) if isinstance(entry, msgspec.Meta))
            msgspec.structs.force_setattr(self, "usual", next((extra["usual"] for entry in metadata if (extra := entry.extra) is not None and "usual" in extra), None))

    @property
    def record(self) -> type[R]:
        """Type of the controls accepted by this effect."""
        return self._record

    @cached_property
    def kind(self) -> Identifier:
        """Key of the record class, which names groups and commands."""
        return item_key(self.record)

    @property
    def title(self) -> str:
        """Record class name in words."""
        return label(self.record.__name__)

    @property
    def description(self) -> str | None:
        """Documentation of the record class."""
        return inspect.getdoc(self.record)

    @property
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        """Groups of the effect, each used by one entry alone."""
        return Ownership(kind=bpy.types.CompositorNodeTree, key=self.kind, persistence=Persistence.USED, single=False)

    @cached_property
    def hidden(self) -> tuple[Socket, ...]:
        """Inputs the scene writes and no panel shows."""
        return tuple(msgspec.structs.replace(socket, hide_in_modifier=True) for part in self.derives for socket in part.sockets)

    # --- [CONTROLS]

    @property
    def default(self) -> R | None:
        """Record at its class defaults, `None` for a class only a scene or a file can fill."""
        return None if any(field.required for field in msgspec.structs.fields(self.record)) else self.record()

    @cached_property
    def interface(self) -> Interface:
        """Controls a new effect shows before receiving a scene or file."""
        if self.layout is not None:
            return self.layout
        return Interface() if (record := self.default) is None else controlled(record)

    def seeded(self, scene: bpy.types.Scene, start: Start | None = None, /) -> Outcome[R]:
        """Returns the record a new effect begins with, at one of its starts where one is given."""
        match self.source:
            case None | FromFile() if start is not None:
                return typed(self.record, self.kind, start.record)
            case FromFile():
                return Error(Fault.of(Reason.ABSENT, self.kind, member="file"))
            case None:
                return Ok(self.record())
            case source:
                first = typed(self.record, self.kind, source(scene))
                return first if start is None else first.map(lambda record: msgspec.structs.replace(record, **stated_fields(start.record)))

    def interface_of(self, entry: Entry[CompositorRecord], /) -> Interface:
        """Inputs of the group an entry needs: its controls, the hidden inputs, and the blend where the result mixes."""
        shown = self.layout if self.layout is not None else controlled(entry.record)
        mixing = () if self.mix is Mix.REPLACE else (InterfacePanel.of(item_key(Entry.blend), Blend() if entry.blend is None else entry.blend),)
        return msgspec.structs.replace(shown, inputs=(*shown.inputs, *self.hidden), panels=(*shown.panels, *mixing))

    def controls(self, entry: Entry[CompositorRecord], /) -> Mapping[Identifier, Part]:
        """Controls an entry shows, by input key. The blend counts where the entry states one."""
        shown = frozenset(socket.key for socket in self.interface_of(entry).input_sockets())
        blend = () if entry.blend is None or self.mix is Mix.REPLACE else controls(entry.blend, Entry.blend)
        return MappingProxyType({key: part for key, part in (*controls(entry.record), *blend) if key in shown})

    def key[T: CompositorRecord](self, entry: Entry[T], control: Callable[[Entry[T]], object], /) -> Identifier:
        """Returns the input key of the control a function picks from an entry, as `lambda entry: entry.record.veil.size`.

        Raises:
            TypeError: The function picks something that has no input.
        """
        keys = {key: key for key in self.controls(entry)}
        picked = control(entry.with_controls(keys))
        if not isinstance(picked, str) or picked not in keys:
            raise TypeError(f"{self.title} has no input for {picked!r}")
        return picked

    def values(self, entry: Entry[CompositorRecord], /) -> Mapping[Identifier, Value | EditorSettings]:
        """Input values an entry states, a curve or ramp as its record."""
        return {
            key: part.value if isinstance(part.value, EditorSettings) else socket.default_value
            for key, part in self.controls(entry).items()
            for socket in (part.socket,)
            if socket is not None and (isinstance(part.value, EditorSettings) or socket.default_value is not None)
        }

    @cached_property
    def _defaults(self) -> Mapping[Identifier, object]:
        return {} if (record := self.default) is None else MappingProxyType({key: part.value for key, part in self.controls(Entry(record)).items()})

    def structure[T: CompositorRecord](self, entry: Entry[T], /) -> Entry[T]:
        """Returns the entry with every control at its default, which leaves what shapes the group: fixed fields, and which masks there are."""
        masks = () if entry.blend is None else tuple(BlendMask(key=mask.key) for mask in entry.blend.masks)
        return Entry(replace_controls(entry.record, self._defaults), blend=Blend(masks=masks), key=entry.key)

    @staticmethod
    def filled[T: CompositorRecord](structure: Entry[T], values: Mapping[Identifier, Value | EditorSettings], /) -> Outcome[Entry[T]]:
        """Returns the entry a structure and the values of its inputs make."""
        drawn = {key: value for key, value in values.items() if isinstance(value, EditorSettings)}
        plain = {key: value for key, value in values.items() if not isinstance(value, EditorSettings)}
        blend = Blend() if structure.blend is None else structure.blend
        return decode_controls(structure.record, plain).bind(
            lambda record: decode_controls(blend, plain, Entry.blend).map(lambda mixing: Entry(record, blend=mixing, key=structure.key).with_controls(drawn))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def controlled(record: CompositorRecord, /) -> Interface:
    """Returns the sockets and panels of a record's controls, those it takes over from a base effect after its own."""
    held = Interface.from_record(record)
    taken = frozenset(name for base in type(record).__mro__[1:] if issubclass(base, CompositorRecord) for name in base.__struct_fields__)
    inputs, panels = sorted(held.inputs, key=lambda socket: socket.key in taken), sorted(held.panels, key=lambda panel: panel.key in taken)
    return msgspec.structs.replace(held, inputs=tuple(inputs), panels=tuple(panels))


def numbered[R: CompositorRecord](record: R, scene: bpy.types.Scene, /) -> Outcome[R]:
    """Returns a record whose seeds lie above every seed the effects of a scene hold, so that two of one effect draw different patterns."""
    ((_, marks),) = value_types(Seed)
    seeds = {key: part.socket.name for key, part in controls(record) if part.socket is not None and any(marks[0] in metadata for _, metadata in value_types(part.annotation))}
    names = frozenset(seeds.values())
    if not seeds:
        return Ok(record)

    held = accumulated(
        runtime_properties(effect, f"inputs.{socket.identifier}").bind(lambda found: sample(found, "value")).map(lambda held: float(held[0]))
        for effect in scene.compositor_effects
        if effect.node_group is not None
        for socket in interface_sockets(effect.node_group)
        if isinstance(socket, bpy.types.NodeTreeInterfaceSocketInt) and socket.name in names
    )
    return held.map(lambda values: replace_controls(record, dict.fromkeys(seeds, int(max(values, default=-1.0)) + 1)))


def stated_fields(record: CompositorRecord, /) -> dict[str, object]:
    """Returns the fields of a record that hold another value than their default."""
    fields = ((field.name, field.default if field.default_factory is msgspec.NODEFAULT else field.default_factory()) for field in msgspec.structs.fields(record))
    return {name: value for name, default in fields if (value := getattr(record, name)) != default}


def stated[T](control: T | Expr, /) -> T:
    """Returns the value a control holds, from a record of values.

    Raises:
        TypeError: The control reads a socket, as in a record a graph is built from.
    """
    match control:
        case Expr(kind=kind):
            raise TypeError(f"A control reads {kind.__name__}, not a value")
        case value:
            return value


def needs_preparation(record: CompositorRecord, /) -> TypeGuard[StagedEffect]:
    """Whether an effect works outside the compositor with these controls."""
    return isinstance(record, StagedEffect) and record.has_preparation


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Capture",
    "CompositorEffect",
    "CompositorRecord",
    "DerivedInputs",
    "EffectScale",
    "Entry",
    "FromFile",
    "LightTermEffect",
    "Mix",
    "PassThrough",
    "Prepared",
    "ResultOverBase",
    "Stage",
    "StagedEffect",
    "Start",
    "Stateful",
    "stated",
]
