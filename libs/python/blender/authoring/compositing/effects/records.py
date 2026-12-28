"""Compositor effects as records of their controls, with the blend an entry gives its result."""

from abc import abstractmethod
from collections.abc import Callable, Mapping
from enum import auto, Enum, StrEnum
from typing import ClassVar, final, override, TypeGuard

import bpy
from expression import Ok, Option
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.operations.blending import Blend
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import decoded
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.integration import Estimate, Precision
from rasm.records.faults import Outcome
from rasm.records.fields import Name
from rasm.records.structs import Case
from rasm.render_outputs.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------

type Prepared = OpenImageIO.ImageBuf | Estimate[OpenImageIO.ImageBuf] | Mapping[Key, Value] | tuple[Raster, Raster]


class Mix(Enum):
    """Alpha and blending policy for an effect occurrence."""

    INPUT = auto()
    RESULT = auto()
    STRAIGHT = auto()
    REPLACE = auto()


class EffectScale(StrEnum):
    """Spatial detail scale governing preview rendering (downscaled frame vs 1:1 pixel crop)."""

    BROAD = auto()
    FINE = auto()


class ResultOverBase(msgspec.Struct, frozen=True, kw_only=True):
    """Effect result and replacement blend base in the operation colorspace."""

    result: Expr
    base: Expr


class Stage(msgspec.Struct, frozen=True, kw_only=True):
    """Captured scene-linear image, camera geometry and evaluated entry inputs for one view of a preparation."""

    identity: Identity
    values: Mapping[Key, Value]
    config: PyOpenColorIO.Config
    image: OpenImageIO.ImageBuf
    rasters: tuple[Raster, Raster]
    scene: bpy.types.Scene
    precision: Precision


class CompositorRecord(Case, frozen=True, kw_only=True):
    """Compositor effect whose fields are its controls, each a socket of the effect's group.

    A nested record is a panel. A field marked `Fixed`, a curve and a ramp shape the graph and take
    no socket. The group stores those, and the entry's inputs hold the value of every control.
    """

    @property
    def requested(self) -> Callable[[str], Outcome[PassRequest]] | None:
        """Pass requirements, absent for a graph reading no render passes."""
        return None

    @property
    def operation_space(self) -> Name | None:
        """Operation colorspace, absent in the scene working space."""
        return None

    @abstractmethod
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr | ResultOverBase]:
        """Builds the compositor output from the entering image, each control of this record reading its socket."""


class PassThrough(CompositorRecord, frozen=True, kw_only=True):
    """Compositor effect that preserves the incoming image."""

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr | ResultOverBase]:
        """Uses the incoming color as the effect output."""
        return Ok(inputs.color)


class StagedEffect(PassThrough, frozen=True, kw_only=True):
    """Effect that processes pixels or computes graph inputs before compositing."""

    prepared_when: ClassVar[Socket | None] = None

    @property
    def has_preparation(self) -> bool:
        """Whether the current effect settings need a preparation stage."""
        return True

    @abstractmethod
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Prepares one evaluated view, each control of this record holding the value the entry has there."""

    def prepared(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Reads the controls from the stage's evaluated inputs, then prepares the view."""
        return decoded(self, stage.values).bind(lambda held: held.prepare(stage))


@final
class Entry[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, rename={"_record": "record"}):
    """Compositor entry record with the blend of its result over its input."""

    _record: R
    blend: Blend = Blend()

    @property
    def record(self) -> R:
        """Effect record persisted with the entry's blend."""
        return self._record


# --- [OPERATIONS] -----------------------------------------------------------------------


def requires_preparation(entry: Entry, /) -> TypeGuard[Entry[StagedEffect]]:
    """Select entries that need a rendered input before their graph runs."""
    return isinstance(entry.record, StagedEffect) and entry.record.has_preparation


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompositorRecord", "EffectScale", "Entry", "Mix", "PassThrough", "Prepared", "ResultOverBase", "Stage", "StagedEffect", "requires_preparation"]
