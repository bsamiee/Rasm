"""Commands, menus and file drops for the effects of a catalog, and the updates that keep them in step with their scenes."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
from functools import cached_property, partial
from itertools import chain
from pathlib import Path
from typing import Annotated, Final, Never, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_MT_add_compositor_effect
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import FileHandler, OpenFiles
from rasm.addons.operators.operator import Call, Draw, Operator, OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.blend_files.assets.publishing import AssetMetadata, publish_assets
from rasm.blend_files.registration import AssetDestination
from rasm.compositing.color.working_space import ColorUser, group_users, unmanaged, WorkingSpace
from rasm.compositing.effects.catalog import EffectCatalog, Offer, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, FromFile
from rasm.compositing.effects.entries import is_staged, placed_effects, PlacedEffect, Toward
from rasm.compositing.effects.graphs import FRAME_READS
from rasm.compositing.operations.blending import Blend
from rasm.compositing.panels.fields import Choice, FieldEditor
from rasm.compositing.stacks.layers import OWNERSHIP
from rasm.compositing.stacks.store import PlacedStack, SceneStacks
from rasm.compositing.strips import StripEffects
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.keys import GroupUser
from rasm.nodes.trees.links import dependent_trees
from rasm.records.faults import accumulated, combined, Outcome, present
from rasm.records.fields import Identifier
from rasm.records.iterables import grouped
from rasm.records.names import words
from rasm.records.progress import continued

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

TREE_ICON: Final = Descriptor.of(bpy.types.SpaceNodeEditor, "tree_type", bpy.types.EnumProperty).prop.enum_items[rna_definition(bpy.types.CompositorNodeTree).identifier].icon

LAYER_READS: Final = (
    (bpy.types.ColorManagedSequencerColorspaceSettings, "name"),
    (bpy.types.RenderSettings, "film_transparent"),
    (bpy.types.RenderSettings, "use_multiview"),
    (bpy.types.SceneRenderView, "name"),
    (bpy.types.SceneRenderView, "use"),
    (bpy.types.ViewLayer, "name"),
    (bpy.types.ViewLayer, "use"),
    (bpy.types.Object, "lightgroup"),
    (bpy.types.World, "lightgroup"),
)

# --- [TYPES] ----------------------------------------------------------------------------


class EffectForm(bpy.types.PropertyGroup):
    """Names the scene effect a command acts on."""

    name: Annotated[str, bpy.props.StringProperty(name="Effect", description="Name of the compositor effect")]

    @staticmethod
    def placed[F: EffectForm, R: CompositorRecord](call: Call[F], effect: CompositorEffect[R], /) -> Outcome[PlacedEffect[R]]:
        """Returns the effect a command acts on, which has to be of one kind."""
        return context_member(call.context, bpy.types.Scene).bind(
            lambda scene: present(effect.title, call.properties.name, next((held for held in placed_effects(scene, effect, call.addon.manifest.id) if held.owner.name == call.properties.name), None))
        )


class Shift(EffectForm):
    """Effect to move, and where."""

    toward: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Toward",
            items=enum_items((
                *((move.name, move.name.title(), f"Move effect one place {move.name.lower()} the stack") for move in Toward),
                ("PROCESSING_ORDER", "Processing Order", "Move effect into processing order"),
            )),
            default="PROCESSING_ORDER",
        ),
    ]


class EffectCommands(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Offers a catalog's effects to an artist: the Add menu, the commands of an effect, file drops, and the updates that follow an edit of the scene."""

    catalog: EffectCatalog

    def on(self, addon: Addon, scene: bpy.types.Scene, /) -> SceneEffects:
        """Returns the effects of a scene."""
        return SceneEffects(scene, self.catalog, addon.manifest.id)

    def called[F: bpy.types.PropertyGroup](self, call: Call[F], /) -> Outcome[SceneEffects]:
        """Returns the effects of the scene a command runs in."""
        return context_member(call.context, bpy.types.Scene).map(partial(self.on, call.addon))

    def sequences(self, addon: Addon, scene: bpy.types.Scene, edited: frozenset[int] | None = frozenset(), /) -> tuple[SceneEffects | StripEffects, ...]:
        """Returns the effects of a scene, and those of each strip that is shown now or runs one of the `edited` groups, of every strip while `None`."""

        def due(strip: bpy.types.Strip) -> bool:
            groups = _groups(strip)
            return bool(groups) and (edited is None or strip.left_handle <= scene.frame_current < strip.right_handle or not groups.isdisjoint(edited))

        strips = () if scene.sequence_editor is None else scene.sequence_editor.strips_all
        return self.on(addon, scene), *(StripEffects(strip, self.catalog, addon.manifest.id) for strip in strips if due(strip))

    # --- [COMMANDS]

    @cached_property
    def adding(self) -> Operator[Choice]:
        """Command that adds the chosen effect."""
        items = enum_items(row.item for row in self.catalog.offers.values())
        return Operator(form=Choice, callbacks={"kind": PropertyCallbacks(items=items)}, run=self.add_effect)

    @cached_property
    def opening(self) -> tuple[tuple[CompositorEffect, FromFile, Operator], ...]:
        """Effects made from files, each with the command that opens them."""

        def command(effect: CompositorEffect, opened: FromFile) -> Operator:
            return Operator(key=f"add_{effect.kind}", invoke=OpenFiles(extensions=lambda _: opened.extensions()), run=partial(self.open_effect, opened.of))

        return tuple((effect, opened, command(effect, opened)) for effect in self.catalog.effects for opened in (effect.source,) if isinstance(opened, FromFile))

    @cached_property
    def edits(self) -> Mapping[Callable[[Call[Never]], object], OperatorType]:
        """Editing operators by the command they run, shared by the header and stack controls."""
        operators = (
            Operator(form=Shift, run=self.move_effect),
            Operator(form=EffectForm, icon="DUPLICATE", run=self.duplicate_effect),
            Operator(form=EffectForm, run=self.remove_effect),
            Operator(form=EffectForm, icon="LOOP_BACK", run=self.reset_effect),
        )
        return {operator.run: operator for operator in operators}

    @cached_property
    def fields(self) -> FieldEditor:
        """Buttons and commands for the fields of an effect that take no socket."""
        return FieldEditor(catalog=self.catalog)

    def add_effect(self, call: Call[Choice]) -> Outcome[OperatorResult]:
        """Add the chosen effect at its place in the processing order, in place of the one that holds the same rank."""

        def added(effects: SceneEffects, row: Offer) -> Outcome[OperatorResult]:
            if row.start is None and row.exclusive and effects.entries(row.effect):
                return Ok(Cancelled(reason=f"The scene has {row.title} already"))
            return row.entry(effects.scene).bind(lambda entry: effects.place(entry).map(lambda _: Finished()))

        return combined(self.called(call), self.catalog.offer(call.properties.kind)).bind(added)

    def open_effect(self, of: Callable[[str], CompositorRecord], call: Call) -> Outcome[OperatorResult]:
        """Add an effect for each chosen file."""
        return self.called(call).bind(lambda effects: accumulated(effects.place(Entry(of(str(path)))) for path in call.paths)).map(lambda _: Finished())

    def reset_effect(self, call: Call[EffectForm]) -> Outcome[OperatorResult]:
        """Reset effect to its first values, with no mask."""
        return (
            self
            .called(call)
            .bind(lambda effects: effects.find(call.properties.name).bind(lambda held: held.effect.seeded(effects.scene).bind(lambda record: held.write(Entry(record, blend=Blend())))))
            .map(lambda changed: Finished() if changed else Cancelled(reason=f"{call.properties.name} has its first values"))
        )

    def move_effect(self, call: Call[Shift]) -> Outcome[OperatorResult]:
        """Move effect up, down, or to processing order."""
        moved = self.called(call).bind(lambda effects: effects.move(call.properties.name, Toward.__members__.get(call.properties.toward)))
        return moved.map(lambda changed: Finished() if changed else Cancelled(reason=f"{call.properties.name} is there already"))

    def duplicate_effect(self, call: Call[EffectForm]) -> Outcome[OperatorResult]:
        """Copy effect with its values, masks and keyframes."""
        return self.called(call).bind(lambda effects: effects.duplicate(call.properties.name)).map(lambda _: Finished())

    def remove_effect(self, call: Call[EffectForm]) -> Outcome[OperatorResult]:
        """Remove compositor effect with its keyframes."""
        return self.called(call).bind(lambda effects: effects.remove(call.properties.name)).map(lambda _: Finished())

    # --- [CONTROLS]

    @cached_property
    def menu(self) -> Menu:
        """Add menu of every effect, a submenu for each category in processing order.

        A search in it finds an effect by its synonyms as well, listed as "VHS ▸ Analog Damage".
        """
        openers = {effect.kind: operator for effect, _, operator in self.opening}
        return self.listed(self.adding.key, self.adding.description, self.catalog.offers.values(), lambda key: openers.get(key, OperatorCall(self.adding, {"kind": key})))

    @staticmethod
    def listed(key: Identifier, description: str, rows: Iterable[Offer], target: Callable[[Identifier], OperatorType | OperatorCall], /, *, title: str | None = None) -> Menu:
        """Returns a menu of effects and the settings they can begin with by category, or one flat list where one category holds all."""
        groups = grouped((row.effect.category if row.effect.category is not None else bpy.path.display_name(row.phase.key), partial(searchable, row, target(row.key))) for row in rows)
        submenus = tuple(Menu(key=f"{key}_{'_'.join(map(str.lower, words(name)))}", title=name, description=f"{name}: {description}", items=items) for name, items in groups.items())
        return Menu(key=key, title=title, description=description, items=submenus[0].items if len(submenus) == 1 else tuple(map(Button, submenus)), search=True)

    def slider[R: CompositorRecord](self, title: str, effect: CompositorEffect[R], control: Callable[[Entry[R]], object], /) -> Draw[BpyStruct]:
        """Returns one control of the first effect of a kind as a slider under a title of its own, or a button that adds the effect while the scene has none."""

        def drawn(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
            for scene in context_member(context, bpy.types.Scene).to_option().to_list():
                held = option.of_optional(next(iter(self.on(addon, scene).entries(effect)), None)).bind(lambda placed: placed.input(control).to_option())
                match held:
                    case Some(value):
                        layout.prop(value, "value", text=title, slider=True)
                    case _:
                        Button(OperatorCall(self.adding, {"kind": effect.kind}), text=f"Add {title}", icon="ADD").draw(layout, context, addon)

        return drawn

    # --- [REGISTRATION]

    @contextmanager
    def declarations(self, addon: Addon, /) -> Generator[Declarations]:
        """Registers the commands and keeps every scene's effects and stacks up to date."""
        spaces: frozenset[rna_enums.SpaceTypeItems] = frozenset({"NODE_EDITOR", "IMAGE_EDITOR"})
        reads = dict.fromkeys((*FRAME_READS, *(read for effect in self.catalog.effects for part in effect.derives for read in part.reads)))

        def brought(scene: bpy.types.Scene, edited: frozenset[int] | None) -> Outcome[bool]:
            if is_staged(scene):
                return Ok(False)
            stacks = SceneStacks(self.on(addon, scene))
            sequences = (*self.sequences(addon, scene, edited), stacks)

            def maintained(held: PlacedEffect | PlacedStack) -> Outcome[bool]:
                requested = held.structure().map(lambda entry: (request := entry.record.requested) is not None and bool(request.passes)) if isinstance(held, PlacedEffect) else Ok(False)
                stale = combined(held.group, requested).map(lambda tree, passes: edited is None or tree.session_uid in edited or passes)
                rebuilt = stale.bind(lambda rebuild: held.rebuild() if rebuild else Ok(False))
                return rebuilt.bind(lambda changed: held.refresh().map(lambda wrote: changed or wrote))

            def refreshed(repaired: tuple[bool, ...]) -> Outcome[bool]:
                wrote = accumulated(maintained(held) for sequence in sequences for held in sequence.entries())
                return wrote.bind(lambda found: stacks.effects.settle().map(lambda settled: settled or any((*repaired, *found))))

            return accumulated(sequence.repair() for sequence in sequences).bind(refreshed)

        def loaded() -> Outcome[None]:
            return accumulated(brought(scene, None) for scene in bpy.data.scenes if scene.is_editable).map(lambda _: None)

        def framed(scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> Outcome[None]:
            evaluated = graph.scene_eval
            if evaluated is None or is_staged(scene):
                return Ok(None)
            running = (*self.sequences(addon, scene), *SceneStacks(self.on(addon, scene)).entries())
            return accumulated(held.refresh(evaluated) for held in running).map(lambda _: None)

        def resolve(handle: IdReference[bpy.types.Scene], edited: frozenset[int] | None) -> Outcome[Option[str]]:
            return handle.resolve().bind(lambda scene: brought(scene, edited)).map(lambda changed: Some("Refresh Effects") if changed else NOTHING)

        with addon.scheduler.deferred(resolve) as defer:

            def schedule(scenes: Iterable[bpy.types.Scene], edited: frozenset[int] | None = frozenset()) -> Outcome[None]:
                seq.iter(lambda scene: defer(IdReference.of(scene), edited))(scenes)
                return Ok(None)

            def groups_using(changed: tuple[bpy.types.ID, ...]) -> frozenset[int]:
                return frozenset(tree.session_uid for tree in dependent_trees(changed, bpy.types.CompositorNodeTree))

            def updated(scene: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                changed = tuple(original for update in updates if (source := update.id) is not None and isinstance(original := source.original, bpy.types.Image | bpy.types.CompositorNodeTree))
                groups = groups_using(changed)
                peers = (target for target in bpy.data.scenes if target != scene and not groups.isdisjoint(_groups(target)))
                return schedule((scene, *peers), groups)

            yield (
                WorkingSpace(users=self._colored),
                *(effect.ownership for effect in self.catalog.effects),
                OWNERSHIP,
                *(held for effect in self.catalog.effects for held in (*effect.registers, Layout(*effect.rows))),
                *self.edits.values(),
                self.fields,
                save_effect,
                self.adding,
                self.menu,
                Append(target=SCENE_MT_add_compositor_effect, items=(Button(self.menu, icon=TREE_ICON),)),
                *(operator for _, _, operator in self.opening),
                *(FileHandler(key=effect.kind, label=effect.title, extensions=opened.dropped, importing=operator, drop=spaces) for effect, opened, operator in self.opening),
                Handler(bpy.app.handlers.load_post, loaded),
                Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Scene, bpy.types.Action, bpy.types.CompositorNodeTree, bpy.types.Image), updated)),
                Handler(bpy.app.handlers.frame_change_post, framed),
                *(Subscription(owner, (setting.identifier,), lambda: schedule(bpy.data.scenes)) for owner, setting in reads),
                *(Subscription(owner, (name,), lambda: schedule(bpy.data.scenes, None)) for owner, name in LAYER_READS),
                Subscription(bpy.types.Image, ("alpha_mode", "use_half_precision"), lambda: schedule(bpy.data.scenes, groups_using(tuple(bpy.data.images)))),
            )

    def _colored(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[dict[ColorUser, frozenset[Identifier]]]:
        """Returns everything in a scene that runs a group, stacks nested in a layer among them, with the inputs an effect marks as the same in every working space, and the source nodes of layers."""
        effects = self.on(addon, scene)

        def layered[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup](stack: PlacedStack[O]) -> Outcome[tuple[tuple[ColorUser, frozenset[Identifier]], ...]]:
            own = stack.structure().map(lambda held: frozenset(key for lead, (_, entry) in held.effects.items() for key in unmanaged(entry.record, lead)))
            return combined(own, stack.sources(), stack.nested().bind(lambda inner: accumulated(map(layered, inner)))).map(
                lambda keys, nodes, rows: ((stack.owner, keys), *((node, frozenset[Identifier]()) for node in nodes), *chain.from_iterable(rows))
            )

        def alone(user: GroupUser) -> Outcome[tuple[GroupUser, frozenset[Identifier]]]:
            effect = self.catalog.running(user, effects.namespace)
            placed = None if effect is None else PlacedEffect(effect=effect, scene=scene, owner=user, namespace=effects.namespace)
            return Ok((user, frozenset())) if placed is None else placed.structure().map(lambda held: (user, frozenset(unmanaged(held.record))))

        users = accumulated(alone(user) for user in group_users(scene) if user.node_group is not None)
        return combined(users, accumulated(map(layered, SceneStacks(effects).entries()))).map(lambda rows, stacks: dict((*rows, *chain.from_iterable(stacks))))


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(AssetDestination, invoke=Popup[AssetDestination].dialog(), seed=lambda _call, _event: {"catalog": "Effects"}, options=frozenset())
def save_effect(call: Call[AssetDestination]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Save active effect to an asset library."""
    namespace = call.addon.manifest.id

    def active(scene: bpy.types.Scene) -> Outcome[bpy.types.NodeTree]:
        running = option.of_optional(scene.compositor_effects.active).bind(lambda entry: option.of_optional(entry.node_group))
        return present(scene.compositor_effects, "active", running)

    def stored(asset: tuple[tuple[Path, str], bpy.types.NodeTree]) -> Generator[float, None, Outcome[Path]]:
        (folder, catalog), group = asset
        allowed, metadata = write(group, {"allow_usage_in_scene_compositor_effect": True}), AssetMetadata(key=save_effect.key, catalog=catalog)
        return (yield from continued(allowed, lambda _: publish_assets(folder, bpy.path.clean_name(group.name), {group: metadata}, namespace=namespace, keep_marked=True)))

    asset = combined(AssetDestination.chosen(call.properties), context_member(call.context, bpy.types.Scene).bind(active)).outcome
    return (yield from continued(asset, stored)).map(lambda path: Finished.wrote((path,)))


def searchable(row: Offer, target: OperatorType | OperatorCall, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon, /) -> None:
    """Draws the button of a menu row, and one for each synonym while a person searches the menu."""
    Button(target, text=row.title).draw(layout, context, addon)
    synonyms = row.synonyms if getattr(context, "is_menu_search", False) else ()
    names = (name if any(map(str.isupper, name)) else bpy.path.display_name(name) for name in synonyms)
    seq.iter(lambda name: Button(target, text=f"{name} \N{BLACK RIGHT-POINTING SMALL TRIANGLE} {row.title}", translate=False).draw(layout, context, addon))(names)


def _groups(holder: bpy.types.Scene | bpy.types.Strip, /) -> frozenset[int]:
    """Returns the session identifier of every group a scene or a strip runs."""
    return frozenset(user.node_group.session_uid for user in group_users(holder) if user.node_group is not None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCommands", "EffectForm"]
