"""Selects compositor effects with CPU preparation for native renders."""

from collections.abc import Callable
from functools import partial
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import requires_preparation
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.stacks.service import LayerStackService, stacked_by
from rasm.compositing.stacks.staging import stack_stages
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import accumulated, Outcome
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.render import native, render_scope, RenderCall
from rasm.render_sessions.staging.graph import Preparation
from rasm.render_sessions.staging.jobs import StagedJob

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


class StagedRender(msgspec.Struct, frozen=True, kw_only=True):
    """Renders native frames with prepared compositor inputs for enabled CPU effects."""

    rows: SceneEffects
    stacks: Option[Callable[[Identity], Outcome[LayerStackService]]] = NOTHING
    precision: Precision = Precision()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers effect entries, frame sizing, and the native result callbacks."""
        return (self.rows, EXECUTING, FrameSize.attachment, RENDER_ORIGINS)

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Acquires nothing of its own, its prerequisites holding what it reads."""
        return ()

    def targets(self, identity: Identity, scene: bpy.types.Scene, /) -> Outcome[tuple[Preparation, ...]]:
        """Finds render-enabled preparations, including nested stages whose gates can animate."""

        def discovered(stacks: Option[LayerStackService]) -> Outcome[tuple[Preparation, ...]]:
            direct = {held.entry: held.row for held in self.rows.owned(identity, scene)}

            def entry(held: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Preparation, ...]]:
                match direct.get(held), stacks:
                    case CompositorEffect() as row, _:
                        return row.read(identity, held).map(lambda record: ((held, ((), row, record, {})),) if requires_preparation(record) else ())
                    case _, Some(stack):
                        return stacked_by(identity, held.node_group).map(lambda tree: stack_stages(stack, tree).map(lambda found: tuple((held, target) for target in found))).default_value(Ok(()))
                    case _:
                        return Ok(())

            return accumulated(entry(held) for held in scene.compositor_effects if held.enable_for_render).map(lambda found: tuple(target for entries in found for target in entries))

        return self.stacks.map(lambda bind: bind(identity).map(Some)).default_value(Ok(NOTHING)).bind(discovered) if scene.render.use_compositing else Ok(())

    def rendered(self, identity: Identity, scene: bpy.types.Scene, call: RenderCall, *, rasters: Option[tuple[Raster, Raster]] = NOTHING) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Renders a scene through its staged entries, else natively."""
        replay = call.raw is not None and (call.animation or scene.frame_subframe == 0.0)
        direct = partial(native, identity, scene, call)

        def prepared(staged: tuple[Preparation, ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            job = StagedJob(identity, scene, self.precision, rasters)
            selected = Ok(staged) if call.animation else job.staging.active(staged)
            return selected.bind(lambda entries: job.rendered(call, entries) if replay or entries else direct())

        def scoped(layer: Option[bpy.types.ViewLayer]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with render_scope(scene, layer):
                return self.targets(identity, scene).bind(lambda staged: prepared(staged) if replay or staged else direct())

        return call.selected_layer(scene).bind(scoped)


__all__ = ["StagedRender"]
