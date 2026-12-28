"""One order of effects with its layer stacks, previews, editors and render."""

from collections.abc import Callable, Mapping
from functools import cached_property
from types import MappingProxyType
from typing import final

import bpy
from expression import NOTHING, Ok, Option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.effects.catalog import EffectCatalog, Phase
from rasm.compositing.effects.declaration import CompositorEffect
from rasm.compositing.effects.entries import Pinned, StackEnd
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.panels.effects import EntryEditor
from rasm.compositing.panels.layer_stack import LayerStackEditor
from rasm.compositing.preparation.render import StagedRender
from rasm.compositing.previews.effects import EffectTiles
from rasm.compositing.stacks.layers import LayerStack, PINNED
from rasm.compositing.stacks.looks import Look
from rasm.compositing.strips import StripCommands
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Outcome
from rasm.render.compositor_effects import Enabled
from rasm.render.files.controls import FileOutputs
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
    looks: Mapping[str, Look[LayerStack]] = MappingProxyType({})
    view: Callable[[Addon, bpy.types.Scene], Outcome[Option[DisplayView]]] = lambda _addon, _scene: Ok(NOTHING)

    @property
    def prerequisites(self) -> Declarations:
        """Services the chain registers."""
        return (self.commands, self.stack_editor, self.render, self.tiles, StripCommands(catalog=self.catalog), self.editor)

    @cached_property
    def catalog(self) -> EffectCatalog:
        """Effects with their order, which a script reads and places effects by."""
        return EffectCatalog(phases=self.phases, closing=self.closing, pinned=(PINNED, Pinned(ownership=FileOutputs.ownership, edge=StackEnd.TAIL, enables=frozenset({Enabled.RENDER}))))

    @cached_property
    def commands(self) -> EffectCommands:
        """Menu, commands and file drops of the effects."""
        return EffectCommands(catalog=self.catalog)

    @cached_property
    def render(self) -> StagedRender:
        """Renderer preparing the images effects compute outside the compositor."""
        return StagedRender(catalog=self.catalog)

    @cached_property
    def tiles(self) -> EffectTiles:
        """Pictures of each effect and look over the captured frame."""
        return EffectTiles(catalog=self.catalog, preview=PreviewScene(render=self.render))

    @cached_property
    def stack_editor(self) -> LayerStackEditor:
        """Editor of the layer stacks, their looks and layered exports."""
        return LayerStackEditor(commands=self.commands, looks=self.looks, view=self.view, tile=self.tiles.icon)

    @cached_property
    def editor(self) -> EntryEditor:
        """Editor of the scene's active effect."""
        return EntryEditor(commands=self.commands, header=(ENTRY_LOCKS.row(""),), leading=(self.tiles,), trailing=(ENTRY_LOCK_PANEL,))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectChain"]
