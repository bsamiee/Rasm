"""One order of effects with its layer stacks, previews, editors and render."""

from collections.abc import Callable, Mapping
from functools import cached_property
from itertools import starmap
from types import MappingProxyType
from typing import final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.effects.entries import Pinned, StackEnd
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase, StageBorder
from rasm.compositing.effects.presets import Valued
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.panels.effects import EntryEditor
from rasm.compositing.panels.layer_stack import LayerStackEditor
from rasm.compositing.preparation.render import StagedRender
from rasm.compositing.previews.effects import EffectTiles
from rasm.compositing.sequencer.strips import Strips
from rasm.compositing.stacks.graph import TermFiltering
from rasm.compositing.stacks.layers import LayerStack, PINNED
from rasm.compositing.stacks.registration import LayerStacks
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Outcome
from rasm.render.compositor_effects import Enabled
from rasm.render.files.routing import RoutingRow
from rasm.render.previews.scene import PreviewScene
from rasm.render.sets.locks import ENTRY_LOCK_PANEL, ENTRY_LOCKS

# --- [TYPES] ----------------------------------------------------------------------------


@final
class EffectChain(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Effects of an add-on in processing order, with every service that places, stacks, previews and renders them.

    Declaring the chain registers its services. The add-on places their panels, from `editor`, `stack_editor` and `tiles`.
    `closing` is the effect that forms the picture for a display. Phases before the one holding it work on scene-linear light, and no edit moves their effects behind it.
    """

    phases: tuple[Phase, ...]
    closing: CompositorEffect | None = None
    looks: Mapping[str, Valued[LayerStack]] = MappingProxyType({})
    view: Callable[[Addon, bpy.types.Scene], Outcome[Option[DisplayView]]] = lambda _addon, _scene: Ok(NOTHING)
    filtering: TermFiltering | None = None

    @property
    def prerequisites(self) -> Declarations:
        """Services the chain registers."""
        return (self.rows, self.stacks, self.stack_editor, self.render, self.tiles, Strips(rows=self.rows), self.editor)

    @cached_property
    def rows(self) -> SceneEffects:
        """Effects a scene takes, with their ranks, commands and synchronization."""
        kinds = tuple(frozenset(effect.kind for rank in phase.ranked for effect in rank) for phase in self.phases)
        forming = next((index for index, held in enumerate(kinds) if self.closing is not None and self.closing.kind in held), 0)
        leading, trailing = starmap(frozenset[str]().union, (kinds[:forming], kinds[forming:]))
        return SceneEffects(
            phases=self.phases,
            pinned=(PINNED, Pinned(ownership=RoutingRow.ownership, edge=StackEnd.TAIL, enables=frozenset({Enabled.RENDER}))),
            borders=(StageBorder(leading=leading, trailing=trailing, description="Scene-linear effects stay ahead of image formation"),),
        )

    @cached_property
    def stacks(self) -> LayerStacks:
        """Layer stacks of the effects."""
        return LayerStacks(rows=self.rows, filtering=option.of_optional(self.filtering))

    @cached_property
    def render(self) -> StagedRender:
        """Renderer preparing the images effects compute outside the compositor."""
        return StagedRender(rows=self.rows, stacks=Some(self.stacks.bound))

    @cached_property
    def tiles(self) -> EffectTiles:
        """Pictures of each effect and look over the captured frame."""
        return EffectTiles(rows=self.rows, closing=option.of_optional(self.closing), preview=PreviewScene(render=self.render), stacks=Some(self.stacks.bound))

    @cached_property
    def stack_editor(self) -> LayerStackEditor:
        """Editor of the layer stacks, their looks and layered exports."""
        return LayerStackEditor(stacks=self.stacks, before=option.of_optional(self.closing), looks=self.looks, view=self.view, tile=Some(self.tiles.icon))

    @cached_property
    def editor(self) -> EntryEditor:
        """Editor of the scene's active effect."""
        return EntryEditor(rows=self.rows, header=(ENTRY_LOCKS.row(""),), leading=(self.tiles,), trailing=(ENTRY_LOCK_PANEL,))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectChain"]
