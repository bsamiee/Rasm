"""Commands, menus and file drops for the effects of a catalog, and the updates that keep them in step with their scenes."""

from collections import defaultdict
from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager
from functools import cached_property, partial
from pathlib import Path
from typing import Annotated, Final, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_MT_add_compositor_effect
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Content, Layout
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import FileHandler, OpenFiles
from rasm.addons.operators.operator import Call, Draw, Operator, OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.blend_files.assets.libraries import asset_libraries
from rasm.blend_files.assets.publishing import AssetMetadata, publish_assets
from rasm.compositing.color.working_space import unmanaged, WorkingSpace
from rasm.compositing.effects.catalog import EffectCatalog, Offer, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, FromFile
from rasm.compositing.effects.entries import is_staged, placed_effects, PlacedEffect, Toward
from rasm.compositing.effects.graphs import FRAME_READS
from rasm.compositing.operations.blending import Blend
from rasm.compositing.panels.fields import FieldEditor
from rasm.compositing.stacks.layers import OWNERSHIP
from rasm.compositing.stacks.store import PlacedStack, SceneStacks
from rasm.compositing.strips import StripEffects
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.keys import GroupUser
from rasm.nodes.trees.traversal import dependent_trees
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import words
from rasm.render.compositor_effects import group_users, strip_users
from rasm.render.view_layers.passes import PassRequest

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

TREE_ICON: Final = Descriptor.of(bpy.types.SpaceNodeEditor, "tree_type", bpy.types.EnumProperty).prop.enum_items[rna_definition(bpy.types.CompositorNodeTree).identifier].icon

LAYER_READS: Final = ((bpy.types.RenderSettings, "film_transparent"), (bpy.types.ViewLayer, "name"), (bpy.types.ViewLayer, "use"), (bpy.types.Object, "lightgroup"), (bpy.types.World, "lightgroup"))

# --- [TYPES] ----------------------------------------------------------------------------


class EffectForm(bpy.types.PropertyGroup):
    """Names the scene effect a command acts on."""

    name: Annotated[str, bpy.props.StringProperty(name="Effect", description="Name of the compositor effect")]

    @staticmethod
    def placed[F: EffectForm, R: CompositorRecord](call: Call[F], effect: CompositorEffect[R], /) -> Outcome[PlacedEffect[R]]:
        """Returns the effect a command acts on, which has to be of one kind."""
        return context_member(call.context, bpy.types.Scene).bind(
            lambda scene: option.of_optional(next((held for held in placed_effects(scene, effect, call.addon.manifest.id) if held.owner.name == call.properties.name), None)).to_result_with(
                partial(Fault.of, Reason.ABSENT, effect.title, member=call.properties.name)
            )
        )


class Choice(bpy.types.PropertyGroup):
    """Effect a command adds."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Effect to add", items=())]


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


def _library_items(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    return enum_items((library.name, library.name, str(library.folder)) for library in asset_libraries(context) if library.folder is not None)


class Saving(bpy.types.PropertyGroup):
    """Asset library and catalog an effect is saved to."""

    library: Annotated[str, bpy.props.EnumProperty(name="Library", items=_library_items)]
    catalog: Annotated[str, bpy.props.StringProperty(name="Catalog", default="Effects")]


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
            groups = {user.node_group.session_uid for user in strip_users(strip) if user.node_group is not None}
            return bool(groups) and (edited is None or strip.left_handle <= scene.frame_current < strip.right_handle or not groups.isdisjoint(edited))

        strips = () if scene.sequence_editor is None else scene.sequence_editor.strips_all
        return self.on(addon, scene), *(StripEffects(strip, self.catalog, addon.manifest.id) for strip in strips if due(strip))

    # --- [COMMANDS]

    @cached_property
    def adding(self) -> Operator[Choice]:
        """Command that adds the chosen effect."""
        items = enum_items(row.item for row in self.catalog.offers.values())
        return Operator.of(Choice, callbacks={"kind": PropertyCallbacks(items=items)})(self.add_effect)

    @cached_property
    def opening(self) -> tuple[tuple[CompositorEffect, FromFile, Operator], ...]:
        """Effects made from files, each with the command that opens them."""

        def command(effect: CompositorEffect, opened: FromFile) -> Operator:
            return Operator(key=f"add_{effect.kind}", invoke=OpenFiles(extensions=lambda _: opened.extensions()), run=partial(self.open_effect, opened.of))

        return tuple((effect, opened, command(effect, opened)) for effect in self.catalog.effects for opened in (effect.source,) if isinstance(opened, FromFile))

    @cached_property
    def moving(self) -> Operator[Shift]:
        """Command that moves an effect one step, or to its place in the processing order."""
        return Operator.of(Shift)(self.move_effect)

    @cached_property
    def duplicating(self) -> Operator[EffectForm]:
        """Command that copies an effect with its keyframes."""
        return Operator.of(EffectForm, icon="DUPLICATE")(self.duplicate_effect)

    @cached_property
    def removing(self) -> Operator[EffectForm]:
        """Command that removes an effect with its keyframes."""
        return Operator.of(EffectForm)(self.remove_effect)

    @cached_property
    def resetting(self) -> Operator[EffectForm]:
        """Command that gives an effect its first values back."""
        return Operator.of(EffectForm, icon="LOOP_BACK")(self.reset_effect)

    @cached_property
    def fields(self) -> FieldEditor:
        """Buttons and commands for the fields of an effect that take no socket."""
        return FieldEditor(catalog=self.catalog)

    @cached_property
    def saving(self) -> Operator[Saving]:
        """Command that saves the group of the active effect as an asset."""
        return Operator.of(Saving, invoke=Popup[Saving].dialog(), options=frozenset())(save_effect)

    def add_effect(self, call: Call[Choice]) -> Outcome[OperatorResult]:
        """Add the chosen effect at its place in the processing order, in place of the one that holds the same rank."""

        def added(effects: SceneEffects, row: Offer) -> Outcome[OperatorResult]:
            if row.start is None and self.catalog.exclusive(row.effect) and effects.entries(row.effect):
                return Ok(Cancelled(reason=f"The scene has {row.title} already"))
            return row.entry(effects.scene).bind(effects.place).map(lambda _: Finished())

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

    # --- [MENU]

    @cached_property
    def menu(self) -> Menu:
        """Add menu of every effect, a submenu for each category in processing order.

        A search in it finds an effect by its synonyms as well, listed as "VHS ▸ Analog Damage".
        """
        openers = {effect.kind: operator for effect, _, operator in self.opening}
        return self.listed(self.adding.key, self.adding.description, self.catalog.offers.values(), lambda key: openers.get(key, OperatorCall(self.adding, {"kind": key})))

    def listed(self, key: Identifier, description: str, rows: Iterable[Offer], target: Callable[[Identifier], OperatorType | OperatorCall], /, *, title: str | None = None) -> Menu:
        """Returns a menu of effects and the settings they can begin with by category, or one flat list where one category holds all."""
        groups: defaultdict[str, list[Content]] = defaultdict(list)
        for row in rows:
            category = bpy.path.display_name(self.catalog.phase(row.effect).key) if row.effect.category is None else row.effect.category
            groups[category].append(partial(searchable, row, target(row.key)))
        submenus = tuple(Menu(key=f"{key}_{'_'.join(map(str.lower, words(name)))}", title=name, description=f"{name}: {description}", items=tuple(items)) for name, items in groups.items())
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

    @cached_property
    def coloring(self) -> WorkingSpace:
        """Handler that converts the colors of effects as the working space of the file changes."""
        return WorkingSpace(stays=self._unmanaged)

    def _unmanaged(self, addon: Addon, scene: bpy.types.Scene, user: GroupUser) -> Outcome[frozenset[Identifier]]:
        effects = self.on(addon, scene)
        match self.catalog.running(user, effects.namespace):
            case None:
                stacks = accumulated(stack.structure() for stack in SceneStacks(effects).entries() if stack.owner == user)
                return stacks.map(lambda found: frozenset(key for held in found for lead, (_, entry) in held.effects.items() for key in unmanaged(entry.record, lead)))
            case effect:
                return PlacedEffect(effect=effect, scene=scene, owner=user, namespace=effects.namespace).structure().map(lambda held: frozenset(unmanaged(held.record)))

    @contextmanager
    def declarations(self, addon: Addon, /) -> Generator[Declarations]:
        """Registers the commands and keeps every scene's effects and stacks up to date."""
        spaces: frozenset[rna_enums.SpaceTypeItems] = frozenset({"NODE_EDITOR", "IMAGE_EDITOR"})
        reads = dict.fromkeys((*FRAME_READS, *(read for effect in self.catalog.effects for part in effect.derives for read in part.reads)))

        def brought(scene: bpy.types.Scene, edited: frozenset[int] | None) -> Outcome[bool]:
            if is_staged(scene):
                return Ok(False)
            sequences, stacks = self.sequences(addon, scene, edited), SceneStacks(self.on(addon, scene))

            def stale(tree: bpy.types.NodeTree, requested: PassRequest | None = None) -> bool:
                return edited is None or tree.session_uid in edited or (requested is not None and bool(requested.passes))

            def placed(held: PlacedEffect) -> Outcome[bool]:
                rebuilt = combined(held.group, held.structure()).bind(lambda tree, entry: held.rebuild() if stale(tree, entry.record.requested) else Ok(False))
                return rebuilt.bind(lambda changed: held.refresh().map(lambda wrote: changed or wrote))

            def stacked(held: PlacedStack) -> Outcome[bool]:
                return held.group.bind(lambda tree: held.rebuild() if stale(tree) else Ok(False)).bind(lambda changed: held.refresh().map(lambda wrote: changed or wrote))

            def refreshed(repaired: tuple[bool, ...]) -> Outcome[bool]:
                wrote = accumulated((*(placed(held) for effects in sequences for held in effects.entries()), *map(stacked, stacks.entries())))
                return wrote.bind(lambda found: stacks.effects.settle().map(lambda settled: settled or any((*repaired, *found))))

            return accumulated((*(effects.repair() for effects in sequences), stacks.repair())).bind(refreshed)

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
                peers = (target for target in bpy.data.scenes if target != scene and any(tree.session_uid in groups for _, tree in group_users(target)))
                return schedule((scene, *peers), groups)

            yield (
                self.coloring,
                *(effect.ownership for effect in self.catalog.effects),
                OWNERSHIP,
                *(held for effect in self.catalog.effects for held in (*effect.registers, Layout(*effect.rows))),
                self.moving,
                self.duplicating,
                self.removing,
                self.resetting,
                self.fields,
                self.saving,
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def save_effect(call: Call[Saving]) -> Outcome[OperatorResult]:
    """Save active effect to an asset library."""
    chosen, addon = call.properties, call.addon

    def active(scene: bpy.types.Scene) -> Outcome[bpy.types.NodeTree]:
        running = option.of_optional(scene.compositor_effects.active).bind(lambda entry: option.of_optional(entry.node_group))
        return running.to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active"))

    def stored(metadata: AssetMetadata, group: bpy.types.NodeTree, folder: Path) -> Outcome[OperatorResult]:
        name = group.name
        published: list[Path] = []

        def finished(result: Outcome[Path]) -> Outcome[object]:
            def recorded(path: Path) -> None:
                published.append(path)
                addon.log.logger.info("Published compositor effect", effect=name, path=str(path))

            return result.map(recorded)

        return (
            write(group, {"allow_usage_in_scene_compositor_effect": True})
            .bind(lambda _: publish_assets(folder, bpy.path.clean_name(name), {group: metadata}, namespace=addon.manifest.id, keep_marked=True))
            .bind(lambda job: addon.scheduler.run(job.then(finished)).map(lambda _: Finished(reports=(("INFO", f"{'Saved' if published else 'Publishing'} {name} to {job.target}"),))))
        )

    folder = next((library.folder for library in asset_libraries(call.context) if library.name == chosen.library), None)
    metadata = catch(lambda: AssetMetadata(key="save_effect", catalog=chosen.catalog), exception=msgspec.ValidationError)()
    return combined(
        metadata.map_error(partial(Fault.of, Reason.INVALID, chosen.catalog)),
        context_member(call.context, bpy.types.Scene).bind(active),
        option.of_optional(folder).to_result_with(partial(Fault.of, Reason.ABSENT, "Asset libraries", member=chosen.library)),
    ).bind(stored)


def searchable(row: Offer, target: OperatorType | OperatorCall, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon, /) -> None:
    """Draws the button of a menu row, and one for each synonym while a person searches the menu."""
    Button(target, text=row.title).draw(layout, context, addon)
    synonyms = row.synonyms if getattr(context, "is_menu_search", False) else ()
    names = (name if any(map(str.isupper, name)) else bpy.path.display_name(name) for name in synonyms)
    seq.iter(lambda name: Button(target, text=f"{name} \N{BLACK RIGHT-POINTING SMALL TRIANGLE} {row.title}", translate=False).draw(layout, context, addon))(names)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCommands", "EffectForm"]
