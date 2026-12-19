"""Compositor workspace integration: explicit node arrangement and group splicing, active entry editor beside the stock effect list, Blender 5.4 Render Viewer and owned Viewer controls, and native 5.4 Sequencer CompositorStrip / SequencerCompositorModifierData placement."""

from collections.abc import Callable, Generator, Hashable, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from enum import Enum
from functools import cached_property, partial, update_wrapper
from itertools import chain, filterfalse
from pathlib import Path
from types import MappingProxyType, MemberDescriptorType
from typing import Annotated, ClassVar, Final, Protocol, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from bl_ui.space_sequencer import SEQUENCER_MT_modifier_add
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch, traverse
import msgspec
import msgspec.inspect
import PyOpenColorIO
from typing_extensions import TypeForm
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.imaging.color.processors import called, captured_scene_source, converted_image
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Region
from rasm.records import accumulated, amended, combined, Fault, joined, Outcome, Reason, typed

from ...commands.invocations import Open, Popup
from ...commands.operators import Answer, Call, Command, Done, Operator, Placement, PopupKind, PopupTarget, Unchanged
from ...data.ids.ids import Handle
from ...data.ids.ownership import Mark, retained, tracked
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource
from ...data.rna.conditions import AllOf, Condition, Job, Present, Setting
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import id_data, rna, rna_definition, RnaPath, root_in, rooted, Struct, struct_at
from ...data.rna.properties import Callbacks, choices, EnumItem, rebound
from ...errors import HostReason
from ...files.assets import AssetMark, published
from ...nodes.graph import End, INPUTS, OUTPUTS
from ...nodes.interface import Content, Interface, InterfaceKeys, InterfacePanel, item_key, MenuItem, owned, OwnedNodes, socket_at
from ...nodes.reconcile import arrange_tree, arranged_positions, created, endpoints, group_set, linked_sockets, links_of, LOCATION, made, native, node_moves, NodeGroup, ordered, Removed, valued
from ...settings.attachments import Attachment
from ...ui.elements.menus import Append, Dropdown, Menu
from ...ui.elements.panels import Beside, Panel
from ...ui.layout.members import Member
from ...ui.layout.rows import even, FUNCTIONS, gridded, Keywords, Label, Layout, Opens, operator_button, Property, realized, RowContent, RowDraw
from ...ui.layout.sections import field_rows, Section
from ...ui.screens.areas import AreaQuery, areas, EditorState, Located, render_viewer, render_viewer_image, RenderViewerState
from .._outputs.results import INTERMEDIATES
from .._sessions.staging import captured_input
from ..color.spaces import entering_space
from .catalog import Choice, OfferedEffects
from .color_ops import COLOR_INPUT, COLOR_RESULT
from .effects import composites, CompositorEffect, CompositorRecord, Entry, entry_input, EXECUTING, grouped, Named, VIEWER

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type FilePath = Annotated[str, msgspec.Meta(min_length=1)]
type CompositorStripHolder = bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData
type PendingReads = tuple[dict[Handle[bpy.types.Scene], PendingRead], Callable[[Handle[bpy.types.Scene], PendingRead, ImageFile], None]]


class Measure(Protocol):
    """Read of an entry's entering frame writing what it measures into the entry, its name titling the undo step."""

    __name__: str

    def __call__(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile, /) -> Outcome[bool]:
        """Measures the frame into the entry."""
        ...


class StripHolder(Enum):
    """What runs an effect on the active strip, valued by its description."""

    MODIFIER = "Compositor strip modifier on the active strip"
    STRIP = "Compositor strip over the active strip"


# --- [CONSTANTS] ------------------------------------------------------------------------

ACTIVE_STRIP_PATH: Final[RnaPath] = ("workspace", "sequencer_scene", "sequence_editor", "active_strip")
STRIP_KEY: Final[Key] = "strip"

# --- [CHOICES] --------------------------------------------------------------------------


def asset_libraries(_owner: Struct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """User asset library items of the context preferences."""
    return choices(
        tuple(
            (row.name, row.name, row.path)
            for preferences in option.of_optional(context).bind(lambda held: option.of_optional(held.preferences)).to_list()
            for row in preferences.filepaths.asset_libraries
            if isinstance(row, bpy.types.PreferencesAssetLibrary)
        )
    )


# --- [MODELS] ---------------------------------------------------------------------------


class Arranger(msgspec.Struct, frozen=True, kw_only=True):
    """Explicit layered layout for owned nodes executed during reconcile or command runs."""

    across: ClassVar[float] = 80.0
    down: ClassVar[float] = 20.0
    band: ClassVar[float] = 60.0

    def arranged[K: Hashable](
        self, sizes: Mapping[K, tuple[float, float]], links: Iterable[tuple[K, int, K]], banded: Callable[[K], Hashable], origin: Callable[[K], tuple[float, ...]]
    ) -> dict[K, tuple[float, float]]:
        """Computes layered top-left positions for boxes over acyclic `(source, slot, target)` links."""
        return arranged_positions(sizes, links, banded, origin, across=self.across, down=self.down, band=self.band)

    def moves(self, tree: bpy.types.NodeTree, identity: Identity) -> tuple[tuple[str, tuple[float, float]], ...]:
        """Computes changed owned node locations with pre-draw size fallback."""
        return node_moves(tree, identity, across=self.across, down=self.down, band=self.band)

    def arrange(self, tree: bpy.types.NodeTree, identity: Identity) -> Outcome[bool]:
        """Applies layered positions to owned nodes in `tree` directly during reconcile or command execution."""
        return arrange_tree(tree, identity, across=self.across, down=self.down, band=self.band)


class FieldInfo(msgspec.Struct, frozen=True, kw_only=True):
    """Native member path and declared type of one current record field."""

    lens: tuple[MemberDescriptorType, ...]
    annotation: TypeForm[object]

    @property
    def names(self) -> tuple[str, ...]:
        """Field names along the native member path."""
        return tuple(member.__name__ for member in self.lens)


class FieldEdit(Named):
    """Record field of a named entry and the value a pick, number, text, or file writes it to."""

    kind: Annotated[str, bpy.props.StringProperty(name="Effect", description="Record key of the entry's effect", options={"HIDDEN"})]
    field: Annotated[str, bpy.props.StringProperty(name="Field", description="Item key of the record field the edit writes, as the effect's interface keys it", options={"HIDDEN"})]
    choices: Annotated[str, bpy.props.StringProperty(name="Choices", description="Choice labels for the field picker", default="{}", options={"HIDDEN"})]
    choice: Annotated[str, bpy.props.EnumProperty(name="Value", description="Value the field takes", items=())]
    number: Annotated[float, bpy.props.FloatProperty(name="Value", description="Number the field takes")]
    text: Annotated[str, bpy.props.StringProperty(name="Value", description="Text the field takes")]


class ViewTarget(Named):
    """Entry and group output to inspect."""

    node: Annotated[str, bpy.props.StringProperty(name="Node", description="Group node key holding the output", default=INPUTS)]
    socket: Annotated[str, bpy.props.StringProperty(name="Socket", description="Output socket key", default=COLOR_INPUT.key)]


class PendingRead(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Captured input encoding, crop, and consumer for one requested prefix read."""

    name: str
    encoding: Option[PyOpenColorIO.Processor]
    region: Option[Region]
    consume: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect, ImageFile], Outcome[Option[str]]]


class StripChoice(Choice):
    """Effect placement on active sequencer strip."""

    placement: Annotated[str, bpy.props.EnumProperty(name="Placement", items=choices((holder.name, bpy.path.display_name(holder.name.lower()), holder.value) for holder in StripHolder))]


class Saving(bpy.types.PropertyGroup):
    """User asset library and catalog for active effect group."""

    library: Annotated[str, bpy.props.EnumProperty(name="Library", items=asset_libraries)]
    catalog: Annotated[str, bpy.props.StringProperty(name="Catalog", default="Effects")]


# --- [SERVICES] -------------------------------------------------------------------------


class ViewerRead(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Owned prefix captures delivered to one pending consumer per scene, forgotten at file load."""

    @cached_property
    def pending(self) -> Resource[PendingReads]:
        """Pending reads and their scoped delivery queue."""
        return Resource(made=self.held, renewed=Some(lambda held: (dict[Handle[bpy.types.Scene], PendingRead](), held[1])))

    @contextmanager
    def held(self, identity: Identity) -> Generator[PendingReads]:
        """Keeps captured files deliverable while the declaration is acquired."""
        with identity.scheduler.deferred(partial(self.delivered, identity)) as deferred:
            yield dict[Handle[bpy.types.Scene], PendingRead](), deferred

    def entering(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        entry: bpy.types.SceneCompositorEffect,
        consume: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect, ImageFile], Outcome[Option[str]]],
        region: Option[Region] = NOTHING,
    ) -> Outcome[None]:
        """Captures the entry input and its encoding through an isolated native prefix render, then queues delivery."""

        def queued(encoding: Option[PyOpenColorIO.Processor], file: ImageFile) -> None:
            held, deferred = self.pending[identity]
            handle = Handle.of(scene)
            pending = held[handle] = PendingRead(name=entry.name, encoding=encoding, region=region, consume=consume)
            deferred(handle, pending, file)

        def prepared(config: PyOpenColorIO.Config, original: bpy.types.NodeTree, keyed_nodes: OwnedNodes, source: bpy.types.NodeSocket) -> Outcome[None]:
            return (
                entering_space(config, entry, source.identifier)
                .to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="encoding colorspace"))
                .bind(lambda space: captured_scene_source(config, space).map(lambda encoding: (space, encoding)))
                .bind(lambda found: connected_viewer(identity, entry, keyed_nodes, source).bind(lambda _: captured_input(identity, scene, entry, original, found[0])).map(partial(queued, found[1])))
            )

        return joined(
            lambda config, nodes: prepared(config, *nodes),
            called(PyOpenColorIO.GetCurrentConfig, entry.name),
            grouped(entry).bind(lambda tree: (keyed_nodes := OwnedNodes.of(tree, identity)).socket(INPUTS, COLOR_INPUT.key, output=True).map(lambda source: (tree, keyed_nodes, source))),
        )

    def delivered(self, identity: Identity, handle: Handle[bpy.types.Scene], pending: PendingRead, file: ImageFile) -> Outcome[Option[str]]:
        """Consumes captured pixels while the capture is the scene's pending read."""
        held, _ = self.pending[identity]

        def consumed(current: PendingRead) -> Outcome[Option[str]]:
            del held[handle]
            cropped = current.region.map(lambda region: msgspec.structs.replace(file, pixels=file.pixels[region.window(*file.pixels.shape[:2])])).default_value(file)
            return handle.resolve().bind(
                lambda scene: (
                    option
                    .of_optional(scene.compositor_effects.get(current.name))
                    .map(
                        lambda entry: (
                            cleared_viewer(identity, entry)
                            .bind(lambda _: called(PyOpenColorIO.GetCurrentConfig, current.name))
                            .bind(lambda config: converted_image(config, bpy.data.colorspace.working_space, cropped, source=current.encoding))
                            .bind(lambda normalized: current.consume(identity, scene, entry, normalized))
                        )
                    )
                    .default_value(Ok(NOTHING))
                )
            )

        return option.of_optional(held.get(handle)).filter(lambda current: current is pending).map(consumed).default_value(Ok(NOTHING))

    def measuring(self, measure: Measure, /, *, icon: Option["rna_enums.IconItems"] = NOTHING, condition: Option[Condition] = NOTHING) -> Operator[Named]:
        """Builds the command measuring the named entry's entering frame, available while no render runs and the condition holds."""
        running = Job(kind="RENDER")
        return Operator(
            form=Named, run=update_wrapper(partial(self.measured, measure), measure), options=frozenset(), icon=icon, condition=Some(condition.map(lambda held: running & held).default_value(running))
        )

    def measured(self, measure: Measure, call: Call[Named]) -> Outcome[Answer]:
        """Views the named entry's input, the completed frame read by the measure."""
        title = bpy.path.display_name(measure.__name__)

        def consumed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
            return measure(identity, scene, entry, file).map(lambda wrote: Some(title) if wrote else NOTHING)

        return (
            rooted(bpy.types.Scene, call.context)
            .bind(
                lambda scene: (
                    option
                    .of_optional(scene.compositor_effects.get(call.properties.name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=call.properties.name))
                    .bind(lambda entry: self.entering(call.identity, scene, entry, consumed))
                )
            )
            .map(lambda _: Done())
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires pending deliveries and native prefix isolation resources."""
        return self.pending, INTERMEDIATES, EXECUTING


class Viewers(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """View and clear commands over the owned Viewer of offered and pinned entries, targeting both compositor Node Editors and Blender 5.4 Render Viewers."""

    rows: OfferedEffects
    entering: ClassVar[End] = End(node=INPUTS, socket=COLOR_INPUT.key)
    leaving: ClassVar[End] = End(node=OUTPUTS, socket=COLOR_RESULT.key)
    ends: ClassVar[tuple[tuple[str, End], ...]] = (("Input", entering), ("Result", leaving))

    def entry(self, identity: Identity, scene: bpy.types.Scene, name: str) -> Outcome[tuple[bpy.types.SceneCompositorEffect, Option[CompositorEffect]]]:
        """Finds named offered or pinned entry with its offered effect, skipping user groups."""
        keys = frozenset((*self.rows.keyed, *(row.ownership.key for row in self.rows.pinned)))
        return (
            option
            .of_optional(scene.compositor_effects.get(name))
            .bind(lambda entry: option.of_optional(entry.node_group).bind(lambda group: Mark.read(identity, group)).filter(lambda mark: mark.key in keys).map(lambda mark: (entry, mark)))
            .map(lambda pair: (pair[0], option.of_optional(self.rows.keyed.get(pair[1].key))))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def view_output(self, call: Call[ViewTarget]) -> Outcome[Answer]:
        """Show effect group output in place of stack result, connecting the owned Viewer and updating open compositor Node Editors and 5.4 Render Viewers."""
        node_query = AreaQuery(space=bpy.types.SpaceNodeEditor, ui_type=Some(rna_definition(bpy.types.CompositorNodeTree).identifier))
        chosen = call.properties

        def viewed(entry: bpy.types.SceneCompositorEffect, keyed_nodes: OwnedNodes) -> Outcome[None]:
            entering = (
                option
                .of_optional(keyed_nodes.nodes.get(OUTPUTS))
                .bind(lambda output: option.of_optional(keyed_nodes.sockets[OUTPUTS].get(chosen.socket)).bind(lambda identifier: socket_at(output.inputs, identifier).to_option()))
                .bind(lambda socket: Block.of_seq(links_of(socket)).try_head().map(lambda link: endpoints(link)[1]))
                .to_result_with(partial(Fault.of, Reason.ABSENT, keyed_nodes.interface.tree.links, member=chosen.socket))
                if chosen.node == OUTPUTS
                else keyed_nodes.socket(chosen.node, chosen.socket, output=True)
            )
            return entering.bind(partial(connected_viewer, call.identity, entry, keyed_nodes))

        def focus_editors(node_state: EditorState, viewer_state: EditorState, manager: bpy.types.WindowManager) -> Outcome[Answer]:
            render_viewers = tuple(at for at, _ in render_viewers_in(manager.windows))
            node_editors_open = node_query.located(manager.windows)
            applied_viewers = accumulated(viewer_state.applied(at) for at in render_viewers)
            applied_nodes = Block.of_seq(node_editors_open).try_head().map(lambda at: node_state.applied(at).map(lambda _: True)).default_value(Ok(False))
            return combined(
                lambda _viewers, has_node: Done() if has_node or render_viewers else Done(notes=(("INFO", "No compositor Node Editor or Render Viewer open"),)), applied_viewers, applied_nodes
            )

        return joined(
            lambda node_state, viewer_state, scene_entry: (
                grouped(scene_entry[0])
                .map(lambda tree: OwnedNodes.of(tree, call.identity))
                .bind(partial(viewed, scene_entry[0]))
                .bind(lambda _: rooted(bpy.types.WindowManager, call.context).bind(partial(focus_editors, node_state, viewer_state)))
            ),
            EditorState.of(bpy.types.SpaceNodeEditor, {("node_tree_sub_type",): "SCENE", ("show_backdrop",): True}),
            EditorState.of(bpy.types.SpaceImageEditor, {("render_display_compositor",): "ACTIVE_VIEWER"}),
            rooted(bpy.types.Scene, call.context).bind(lambda scene: self.entry(call.identity, scene, chosen.name)),
        )

    def clear_viewer(self, call: Call[Named]) -> Outcome[Answer]:
        """Remove effect Viewer to show stack result."""
        return (
            rooted(bpy.types.Scene, call.context)
            .bind(lambda scene: self.entry(call.identity, scene, call.properties.name))
            .bind(lambda held: cleared_viewer(call.identity, held[0]).map(lambda removed: Done() if removed else Unchanged(reason=f"{held[0].name} has no Viewer")))
        )

    @cached_property
    def viewing(self) -> Operator[ViewTarget]:
        """Command showing an entry's group output."""
        return Operator(form=ViewTarget, run=self.view_output, options=frozenset({"INTERNAL", "UNDO"}))

    @cached_property
    def clearing(self) -> Operator[Named]:
        """Command removing an entry's owned Viewer."""
        return Operator(form=Named, run=self.clear_viewer, options=frozenset({"INTERNAL", "UNDO"}))

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the entering-frame read and the view and clear commands."""
        return READ, self.viewing, self.clearing

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the row of Input, Result, and Clear buttons over the drawing entry."""
        return Ok(partial(self.shown, identity))

    def shown(self, identity: Identity, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the buttons viewing the entry's input and result and clearing its Viewer."""
        match holder:
            case bpy.types.SceneCompositorEffect() as entry:
                line = layout.row(align=True)
                viewed = (operator_button(line, identity, Placement(self.viewing, {"name": entry.name, "node": end.node, "socket": end.socket}), {"text": text}) for text, end in self.ends)
                identity.telemetry.faulted(accumulated((*viewed, operator_button(line, identity, Placement(self.clearing, {"name": entry.name}), {"text": "Clear"}))))
            case _:
                pass


class EntryEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editor of the scene's active compositor entry beside the stock effect list."""

    # --- [STATE]

    rows: OfferedEffects
    header: tuple[RowContent, ...] = ()
    leading: tuple[RowContent, ...] = ()
    trailing: tuple[RowContent, ...] = ()

    # --- [COMMANDS]

    @cached_property
    def form(self) -> type[FieldEdit]:
        """Field edit form, its choices the values the named field's type offers."""
        return rebound(FieldEdit, choice=Callbacks[FieldEdit](items=self.offered))

    @cached_property
    def choosing(self) -> Operator[FieldEdit]:
        """Command picking a field value through a search popup."""
        return Operator(form=self.form, run=self.choose_field_value, invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup))), primary=Some("choice"))

    @cached_property
    def toggling(self) -> Operator[FieldEdit]:
        """Command setting a flag field to the state its button seeds."""
        return Operator(form=self.form, run=self.choose_field_value, named=Some("toggle_field_value"))

    def dialog_operator(self, run: Callable[[Call[FieldEdit]], Outcome[Answer]], member: str, /) -> Operator[FieldEdit]:
        """Command entering one form member in a dialog."""
        return Operator(
            form=self.form,
            run=run,
            invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))),
            draw=Some(lambda layout, _context, properties, _identity: layout.prop(properties, member)),
        )

    @cached_property
    def numbering(self) -> Operator[FieldEdit]:
        """Command entering a field number in a dialog."""
        return self.dialog_operator(self.enter_field_number, "number")

    @cached_property
    def writing(self) -> Operator[FieldEdit]:
        """Command entering field text in a dialog."""
        return self.dialog_operator(self.enter_field_text, "text")

    @cached_property
    def opening(self) -> Operator[FieldEdit]:
        """Command choosing a field file in the file browser."""
        return Operator(form=self.form, run=self.open_field_file, invoke=Some(Open(extensions=lambda _: ())))

    @cached_property
    def viewers(self) -> Viewers:
        """Viewer commands and buttons over the offered and pinned entries."""
        return Viewers(rows=self.rows)

    @staticmethod
    def offered(owner: FieldEdit, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        """Choice labels supplied by the button, valued in snapshot order."""
        labels = msgspec.json.decode(owner.choices, type=dict[str, str])
        return choices((identifier, label, "", "NONE", index) for index, (identifier, label) in enumerate(labels.items()))

    def choose_field_value(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to picked value."""
        chosen = call.properties
        return self.revised(
            call,
            lambda field: (
                field_choices(field.annotation).bind(lambda found: option.of_optional(found.get(chosen.choice))).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.field, member=chosen.choice))
            ).map(lambda held: held[1]),
        )

    def enter_field_number(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to entered number."""
        chosen = call.properties
        return self.revised(
            call, lambda field: field_numeric(field.annotation).to_result_with(partial(Fault.of, Reason.ABSENT, chosen.kind, member=chosen.field)).map(lambda conversion: conversion(chosen.number))
        )

    def enter_field_text(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to entered text."""
        return self.revised(call, lambda _field: Ok(call.properties.text))

    def open_field_file(self, call: Call[FieldEdit]) -> Outcome[Answer]:
        """Set record field to chosen file."""
        return (
            Block
            .of_seq(call.paths)
            .try_head()
            .to_result_with(partial(Fault.of, Reason.ABSENT, call.properties.field, member="file"))
            .bind(lambda path: self.revised(call, lambda _field: Ok(bpy.path.relpath(str(path)))))
        )

    @staticmethod
    def located(edit: FieldEdit, record: msgspec.Struct, /) -> Outcome[FieldInfo]:
        """Resolves an edited field on the current record, absent after its case changes."""
        return (
            option
            .of_optional(declared_fields(record).get(edit.field) if item_key(type(record)) == edit.kind else None)
            .map(lambda held: held[0])
            .to_result_with(partial(Fault.of, Reason.ABSENT, edit.kind, member=edit.field))
        )

    def revised(self, call: Call[FieldEdit], read: Callable[[FieldInfo], Outcome[object]]) -> Outcome[Answer]:
        """Reads the edited value against the current field, decodes it, and rebuilds its immutable ancestors."""
        chosen = call.properties

        def changed(record: CompositorRecord) -> Outcome[CompositorRecord]:
            match self.located(chosen, record).bind(lambda field: read(field).map(lambda val: (field, val))):
                case Ok(pair):
                    field, val = pair
                    subject = ".".join((type(record).__name__, *field.names))
                    try:
                        decoded = msgspec.convert(val, field.annotation)
                        updated = amended(object, record, field.lens, lambda _: decoded)
                    except (ValueError, TypeError) as error:
                        return Error(Fault.of(Reason.INVALID, subject, error))
                    return updated.to_result_with(partial(Fault.of, Reason.ABSENT, subject))
                case Error(faults):
                    return Error(faults)

        return rooted(bpy.types.Scene, call.context).bind(
            lambda scene: self.rows.found(call.identity, scene, chosen.name).bind(
                lambda held: held.row.revised(call.identity, scene, held.entry, changed, form=held.row.record).map(
                    lambda wrote: Done() if wrote else Unchanged(reason=f"{held.entry.name}.{chosen.field} unchanged")
                )
            )
        )

    # --- [DRAWING]

    def parts(self, identity: Identity) -> Outcome[RowDraw]:
        """Realizes each offered effect's body once: grading wheels, record field buttons, registered scene settings, and own rows."""

        def settings[G: bpy.types.PropertyGroup](attachment: Attachment[G]) -> Outcome[RowDraw]:
            return attachment.bound(identity).bind(lambda attached: realized(field_rows(attached.form, attachment.key), identity).map(lambda draw: partial(scened_draw, attached.struct, draw)))

        def body(row: CompositorEffect) -> Outcome[tuple[Key, RowDraw]]:
            scened = accumulated(settings(held) for held in row.registers if isinstance(held, Attachment) and held.owner is bpy.types.Scene)
            wheels = Layout(
                rows=tuple(
                    Layout(
                        rows=(
                            Label(text=panel.title, function=FUNCTIONS["label"]),
                            Layout(
                                rows=(
                                    Layout(
                                        container=Some(partial(gridded, "")),
                                        rows=(Property(target=color, function=FUNCTIONS["template_color_picker"], keywords={"value_slider": True, "lock_luminosity": True, "cubic": True}),),
                                    ),
                                    Property(target=color),
                                    Property(target=slider, keywords={"slider": True}),
                                )
                            ),
                        ),
                        container=Some(lambda layout: layout.column()),
                    )
                    for _, panel, _, _ in row.interface.walked()
                    if isinstance(panel, InterfacePanel) and not panel.panels and len(panel.inputs) == 2
                    for hue, luma in (panel.inputs,)
                    if hue.stock.is_none() and luma.stock.is_none() and hue.base is bpy.types.NodeSocketColor and luma.base is bpy.types.NodeSocketFloat
                    for color, slider in ((Member[type[Struct]](root=bpy.types.bpy_struct, path=("value",), reach=Some(partial(reached_input, identity, socket.key))) for socket in (hue, luma)),)
                ),
                container=Some(even),
            )
            return scened.bind(lambda drawn: realized((wheels, partial(self.fielded, identity, row), *drawn, *row.rows), identity).map(lambda draw: (row.kind, draw)))

        return accumulated(map(body, self.rows.rows)).map(lambda found: partial(self.shown, identity, dict(found)))

    def editing(self, annotation: object, choices_found: Option[Mapping[str, tuple[str, object]]], /) -> Option[Operator[FieldEdit]]:
        """Command editing a field of the type."""
        return (
            Some(self.toggling)
            .filter(lambda _: isinstance(field_form(annotation), msgspec.inspect.BoolType))
            .or_else_with(lambda: choices_found.map(lambda _: self.choosing))
            .or_else_with(lambda: field_numeric(annotation).map(lambda _: self.numbering))
            .or_else_with(lambda: Some(self.opening) if annotation in {FilePath, FilePath | None} else NOTHING)
            .or_else_with(lambda: Some(self.writing) if isinstance(field_form(annotation), msgspec.inspect.StrType) else NOTHING)
        )

    def edited(self, interface: Interface, record: msgspec.Struct, /) -> tuple[tuple[Key, tuple[str, ...], Operator[FieldEdit], Keywords, Mapping[str, float | str]], ...]:
        """Reads edited fields of a record and nested records whose item key names no socket of the interface."""
        declared = frozenset(key for key, item, _, _ in interface.walked() if isinstance(item, tuple))

        def shown(names: tuple[str, ...], current: object, command: Operator[FieldEdit], choices_found: Option[Mapping[str, tuple[str, object]]]) -> Keywords:
            match current:
                case bool() if command is self.toggling:
                    return {"text": bpy.path.display_name(names[-1]), "icon": "CHECKBOX_HLT" if current else "CHECKBOX_DEHLT", "emboss": False}
                case msgspec.Struct():
                    return {"text": MenuItem.of(type(current)).name}
                case _:
                    chosen = choices_found.bind(lambda found: Block.of_seq(found.values()).filter(lambda pair: pair[1] == current).try_head().map(lambda pair: pair[0]))
                    return {"text": chosen.default_with(lambda: f"{current:g}" if isinstance(current, int | float) else bpy.path.basename(str(current)) if command is self.opening else str(current))}

        return tuple(
            (
                key,
                names,
                command,
                shown(names, val, command, choices_found),
                {
                    **choices_found.map(lambda found: {"choices": msgspec.json.encode({identifier: label for identifier, (label, _) in found.items()}).decode()}).default_value(dict[str, str]()),
                    **dict(
                        (("number", float(val)),)
                        if command is self.numbering and isinstance(val, int | float)
                        else (("text", str(val)),)
                        if command is self.writing
                        else (("choice", str(not val)),)
                        if command is self.toggling
                        else ()
                    ),
                },
            )
            for key, (field, val) in declared_fields(record).items()
            if key not in declared
            for names in (field.names,)
            for choices_found in (field_choices(field.annotation),)
            for command in self.editing(field.annotation, choices_found).to_list()
        )

    def fielded(self, identity: Identity, row: CompositorEffect, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws one button per edited record field at any depth, each run of nested fields headed by the names along their path."""
        held = option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, holder)).filter(lambda _: bool(msgspec.structs.fields(row.record)))
        edits = tuple((entry, edit) for entry in held.to_list() for found in identity.telemetry.settled(row.read(identity, entry)).to_list() for edit in self.edited(row.interface, found.record))

        def drawn(edit: tuple[tuple[bpy.types.SceneCompositorEffect, tuple[Key, tuple[str, ...], Operator[FieldEdit], Keywords, Mapping[str, float | str]]], tuple[str, ...]]) -> None:
            (entry, (key, names, command, keywords, seeded)), prior = edit
            match names[:-1]:
                case (_, *_) as heading if heading != prior:
                    layout.label(text=" ".join(map(bpy.path.display_name, heading)))
                case _:
                    pass
            toggled = command is self.toggling
            values = gridded("" if toggled else bpy.path.display_name(names[-1]), layout)
            values.alignment = "LEFT" if toggled else "EXPAND"
            placement = Placement(command, {"name": entry.name, "kind": row.kind, "field": key, **seeded})
            identity.telemetry.faulted(operator_button(values, identity, placement, {**keywords, "translate": False}))

        previous = chain(((),), (edit[1][:-1] for _, edit in edits))
        seq.iter(drawn)(zip(edits, previous))

    @cached_property
    def headed(self) -> Mapping[Key, tuple[tuple[Command, Keywords], ...]]:
        """Header commands of each offered effect by record key: its commands selecting an entry by name, then reset."""
        return MappingProxyType({
            row.kind: tuple(
                (command, command.icon.map(lambda icon: {"text": "", "icon": icon}).default_value(dict[str, str]()))
                for command in (*(held for held in row.registers if isinstance(held, Operator) and issubclass(held.form, Named)), self.rows.resetting)
            )
            for row in self.rows.rows
        })

    def commanded(self, identity: Identity, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the owned entry's header commands."""
        identity.telemetry.faulted(
            accumulated(
                operator_button(layout, identity, Placement(command, {"name": entry.name}), keywords)
                for entry in option.of_optional(try_downcast(bpy.types.SceneCompositorEffect, holder)).to_list()
                for row in self.rows.row(identity, entry).to_list()
                for command, keywords in self.headed[row.kind]
            )
        )

    def shown(self, identity: Identity, parts: Mapping[Key, RowDraw], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the owned entry's body and its curve and ramp editors, logging the conditions an unowned pinned entry misses."""
        match holder:
            case bpy.types.SceneCompositorEffect(node_group=bpy.types.NodeTree() as group) as entry:
                match self.rows.row(identity, entry):
                    case Some(offered):
                        parts[offered.kind](layout, entry, context)
                        node_editors(layout, owned(group, identity).values())
                    case _:
                        identity.telemetry.faulted(accumulated(pinned.checked(context, entry) for pinned in self.rows.pinned if pinned.ownership.marked(identity, group).is_some()))
            case _:
                pass

    # --- [SECTIONS]

    @cached_property
    def section(self) -> Section:
        """Section over the active entry, open by default and dimmed while the scene renders without compositing."""
        header = Layout(builder=Some(lambda identity: Ok((partial(self.commanded, identity),))), container=Some(lambda layout: layout.row(align=True)))
        body = Layout(builder=Some(lambda identity: self.parts(identity).map(lambda draw: (draw,))))
        return Section(
            key="active_effect",
            holder=Some(Member(root=bpy.types.Scene, path=("compositor_effects", "active"))),
            condition=Some(composites),
            rows=(*self.leading, body, self.viewers, *self.trailing),
            header=(*self.header, header),
            opened=True,
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Offered effects the editor draws, with the scene settings and commands they register."""
        return (self.rows,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the field commands and the panel beside the stock effect list."""
        # Wave 2 ui.elements.panels.PanelType declares ClassVar[str] for bl_region_type while bpy-stubs Panel uses instance attr
        return self.toggling, self.choosing, self.numbering, self.writing, self.opening, Panel(section=self.section, at=Beside(SCENE_PT_compositor_effects))  # ty: ignore[invalid-argument-type]


class Strips(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Blender 5.4 Sequencer CompositorStrip and SequencerCompositorModifierData placement over standalone offered effects, plus asset saving."""

    active: ClassVar[Descriptor[bpy.types.PointerProperty]] = Descriptor.of(bpy.types.Context, ACTIVE_STRIP_PATH, bpy.types.PointerProperty)
    placeable: ClassVar[AllOf] = Present(descriptor=active) & ~Setting(
        descriptor=Descriptor(root=bpy.types.Context, owner=ACTIVE_STRIP_PATH, prop=bpy.types.Strip.bl_rna.properties["type"]), accepted=("SOUND",)
    )
    rows: OfferedEffects

    @cached_property
    def placing(self) -> Operator[StripChoice]:
        """Command running the chosen standalone effect on the active strip."""
        return Operator(condition=Some(Strips.placeable), form=StripChoice, callbacks=Some(lambda identity: {"kind": Callbacks(items=partial(self.choices, identity))}), run=self.add_strip_effect)

    def choices(self, identity: Identity, _owner: StripChoice, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        """Native choices from the actual sequencer scene, logging seed failures."""
        return (
            option
            .of_optional(context)
            .bind(lambda ctx: struct_at(ctx, Strips.active.owner, bpy.types.SequenceEditor))
            .bind(lambda struct: id_data(bpy.types.Scene, struct))
            .bind(identity.telemetry.reported(self.rows.standalone))
            .map(lambda rows: choices((row.kind, row.title, row.description) for row in rows))
            .default_value(())
        )

    @cached_property
    def menu(self) -> Menu:
        """Menu of every standalone effect, each placing it on the active strip."""
        return Menu(
            key=self.placing.key,
            description=self.placing.description,
            condition=Some(Strips.placeable),
            body=Dropdown(entries=(Layout(builder=Some(lambda identity: Ok((partial(self.menu_drawn, identity),)))),), search=True),
        )

    def menu_drawn(self, identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the scene's standalone effects after their seed and pass requirements resolve."""
        rows = (
            struct_at(context, Strips.active.owner, bpy.types.SequenceEditor)
            .bind(lambda struct: id_data(bpy.types.Scene, struct))
            .to_result_with(partial(Fault.of, Reason.ABSENT, context.workspace, member=rna(ACTIVE_STRIP_PATH[1:])))
            .bind(self.rows.standalone)
        )
        identity.telemetry.faulted(rows.bind(lambda found: accumulated(operator_button(layout, identity, Placement(self.placing, {"kind": row.kind}), {"text": row.title}) for row in found)))

    def add_strip_effect(self, call: Call[StripChoice]) -> Outcome[Answer]:
        """Run chosen effect on active strip as a native 5.4 `SequencerCompositorModifierData` or `CompositorStrip`."""
        match Strips.active.owner_of(call.context).to_optional():
            case bpy.types.SequenceEditor(active_strip=bpy.types.Strip() as strip, id_data=bpy.types.Scene() as scene) as editor:
                target: Outcome[tuple[bpy.types.Scene, bpy.types.SequenceEditor, bpy.types.Strip]] = Ok((scene, editor, strip))
            case _:
                target = Error(Fault.of(Reason.ABSENT, call.context.workspace, member=rna(ACTIVE_STRIP_PATH[1:])))
        offered = self.rows.offering(call.properties.kind)

        def built(scene: bpy.types.Scene, editor: bpy.types.SequenceEditor, strip: bpy.types.Strip, effect: CompositorEffect, record: CompositorRecord) -> Outcome[Answer]:
            with ExitStack() as rollback:

                def create_holder() -> Outcome[CompositorStripHolder]:
                    match StripHolder[call.properties.placement]:
                        case StripHolder.MODIFIER:
                            return (
                                catch(strip.modifiers.new, exception=RuntimeError)(name=effect.title, type="COMPOSITOR")
                                .map_error(partial(Fault.of, HostReason.REFUSED, strip))
                                .bind(lambda mod: tracked(rollback, strip.modifiers.remove, Ok(mod)))
                                .bind(partial(typed, bpy.types.SequencerCompositorModifierData, strip))
                            )
                        case StripHolder.STRIP:
                            return (
                                catch(editor.strips.new_effect, exception=RuntimeError)(
                                    name=effect.title, type="COMPOSITOR", channel=strip.channel + 1, frame_start=strip.left_handle, length=strip.duration, input1=strip
                                )
                                .map_error(partial(Fault.of, HostReason.REFUSED, strip))
                                .bind(lambda made_strip: tracked(rollback, editor.strips.remove, Ok(made_strip)))
                                .bind(partial(typed, bpy.types.CompositorStrip, strip))
                            )

                placed = (
                    called(PyOpenColorIO.GetCurrentConfig, effect.kind)
                    .bind(lambda config: effect.grouped(call.identity, scene, Entry(record=record), config))
                    .bind(lambda group: made(msgspec.structs.replace(group, key=f"{group.key}_{STRIP_KEY}"), call.identity, of=Some(scene)))
                    .bind(lambda group: arrange_tree(group, call.identity).map(lambda _: group))
                    .bind(lambda group: create_holder().bind(lambda holder: written(holder, ("node_group",), group)))
                )
                return retained(placed, rollback).map(lambda _: Done(notes=(("INFO", f"Added {effect.title} to {strip.name}"),)))

        return joined(lambda tgt, row: row.seeded(tgt[0]).bind(lambda record: built(*tgt, row, record)), target, offered)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns strip group ownerships, placement command, its menu in the stock strip modifier add menu, and asset save command."""
        return (
            *(msgspec.structs.replace(owner, key=f"{owner.key}_{STRIP_KEY}") for row in self.rows.rows for owner in row.ownerships),
            self.placing,
            self.menu,
            Append(target=SEQUENCER_MT_modifier_add, rows=(Opens(target=PopupTarget(self.menu.key, PopupKind.MENU)),)),
            save_effect,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EDITING]


def inserted(
    tree: bpy.types.NodeTree, after: Option[bpy.types.Node], cursor: tuple[float, float], group: NodeGroup, identity: Identity, *, inputs: Mapping[Key, Value] = MappingProxyType({})
) -> Outcome[bpy.types.Node]:
    """Splices `group` after a node's first enabled output, routing each consumer link through `group`, arranging newly created group nodes during execution."""
    selected, active = tuple((node, node.select) for node in tree.nodes), tree.nodes.active
    resources = ExitStack()

    def reselected() -> None:
        seq.iter(lambda row: setattr(row[0], "select", row[1]))(selected)
        tree.nodes.active = active

    def linked_into(target: bpy.types.NodeSocket, incoming: tuple[bpy.types.NodeLink | tuple[bpy.types.NodeSocket, bool], ...]) -> Outcome[None]:
        current = links_of(target)
        original = tuple((endpoints(link)[1], link.is_valid, link.is_muted) for link in current)
        hidden = tuple((socket, socket.hide) for socket in (target, *(source for source, _, _ in original), *(each[0] for each in incoming if isinstance(each, tuple))))

        def relinked() -> None:
            def restored(entry: tuple[bpy.types.NodeSocket, bool, bool]) -> None:
                source, valid, muted = entry
                match tree.links.new(source, target, verify_limits=False):
                    case bpy.types.NodeLink() as link:
                        link.is_valid, link.is_muted = valid, muted
                    case None:
                        pass

            seq.iter(tree.links.remove)(links_of(target))
            seq.iter(restored)(reversed(original))
            seq.iter(lambda row: setattr(row[0], "hide", row[1]))(hidden)

        def linked(each: bpy.types.NodeLink | tuple[bpy.types.NodeSocket, bool]) -> Outcome[bpy.types.NodeLink]:
            match each:
                case bpy.types.NodeLink() as kept:
                    return Ok(kept)
                case source, muted:
                    return linked_sockets(tree, source, target, verify_limits=False, handle_dynamic_sockets=True).bind(lambda link: written(link, ("is_muted",), muted).map(lambda _: link))

        resources.callback(relinked)
        seq.iter(tree.links.remove)(filterfalse(incoming.__contains__, current))
        return traverse(linked, Block.of_seq(incoming)).bind(lambda links: ordered(endpoints(links.head())[3], tuple(links)))

    def spliced(owned_tree: bpy.types.NodeTree, node: bpy.types.Node) -> Outcome[bpy.types.Node]:
        at = after.map(lambda lead: (lead.location_absolute.x + lead.width + Arranger.across, lead.location_absolute.y)).default_value(cursor)

        def rerouted(source: bpy.types.NodeSocket) -> Outcome[None]:
            def socket(sockets: Iterable[bpy.types.NodeSocket]) -> Outcome[bpy.types.NodeSocket]:
                return Block.of_seq(sockets).filter(lambda each: each.enabled and each.type == source.type).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=source.type))

            links = tuple(link for link in links_of(source) if link.is_valid)
            targets = dict.fromkeys(endpoints(link)[3] for link in links)
            return joined(
                lambda input_socket, output_socket: linked_into(input_socket, ((source, False),)).bind(
                    lambda _: accumulated(linked_into(target, tuple((output_socket, link.is_muted) if link in links else link for link in links_of(target))) for target in targets).map(lambda _: None)
                ),
                socket(node.inputs),
                socket(node.outputs),
            )

        def activated(_: object) -> bpy.types.Node:
            tree.nodes.active = node
            return node

        return (
            arrange_tree(owned_tree, identity)
            .bind(lambda _: group_set(node, owned_tree))
            .bind(lambda _: valued(node.inputs, inputs, InterfaceKeys.of(owned_tree, identity).sockets))
            .bind(lambda _: after.bind(lambda lead: Block.of_seq(lead.outputs).filter(lambda each: each.enabled).try_head()).map(rerouted).default_value(Ok(None)))
            .bind(lambda _: LOCATION.write(node, at))
            .bind(lambda _: accumulated(written(each, ("select",), each == node) for each in tree.nodes))
            .map(activated)
        )

    with resources:
        resources.callback(reselected)
        return retained(
            native(type(tree), bpy.types.ShaderNodeGroup).bind(
                lambda kind: made(group, identity).bind(lambda owned_tree: tracked(resources, tree.nodes.remove, created(tree, kind)).bind(partial(spliced, owned_tree)))
            ),
            resources,
        )


# --- [VIEWERS_AND_SEQUENCER]


def render_viewers_in(windows: Iterable[bpy.types.Window]) -> tuple[tuple[Located, RenderViewerState], ...]:
    """Returns every open Blender 5.4 Render Viewer area (`SpaceImageEditor.is_render_viewer`) with its state."""
    return tuple((at, state) for at in areas(windows) for state in render_viewer(at.area.spaces.active).to_list())


def viewer_image(scene: bpy.types.Scene, context: bpy.types.Context | None = None) -> Option[bpy.types.Image]:
    """Resolves the active compositor viewer image via Blender 5.4 `SpaceImageEditor.{is_render_viewer,render_display_compositor}` and `Scene.viewer_image`."""
    from_space = option.of_optional(context).bind(lambda ctx: option.of_optional(try_downcast(bpy.types.SpaceImageEditor, ctx.space_data))).bind(lambda space: render_viewer_image(scene, space))
    return from_space.or_else_with(lambda: option.of_optional(scene.viewer_image))


def sequencer_compositor_groups(scene: bpy.types.Scene) -> tuple[tuple[CompositorStripHolder, bpy.types.NodeTree], ...]:
    """Returns every Blender 5.4 `CompositorStrip` and `SequencerCompositorModifierData` node group attached to `scene.sequence_editor`."""
    editor = scene.sequence_editor
    if editor is None:
        return ()
    strips = tuple((strip, group) for strip in editor.strips_all if isinstance(strip, bpy.types.CompositorStrip) for group in option.of_optional(strip.node_group).to_list())
    modifiers = tuple(
        (modifier, group)
        for strip in editor.strips_all
        for modifier in strip.modifiers
        if isinstance(modifier, bpy.types.SequencerCompositorModifierData)
        for group in option.of_optional(modifier.node_group).to_list()
    )
    return (*strips, *modifiers)


def sequencer_node_editor_state() -> Outcome[EditorState]:
    """Returns the Blender 5.4 `SpaceNodeEditor` state displaying Sequencer compositor node trees (`node_tree_sub_type == 'SEQUENCER'`)."""
    return EditorState.of(bpy.types.SpaceNodeEditor, {("node_tree_sub_type",): "SEQUENCER"})


def cleared_viewer(identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[bool]:
    """Removes owned Viewer, answering whether it existed."""

    def removed(tree: bpy.types.NodeTree) -> Outcome[bool]:
        keyed_nodes = OwnedNodes.of(tree, identity)
        return option.of_optional(keyed_nodes.nodes.get(VIEWER)).map(lambda viewer: Removed(item=viewer).applied(keyed_nodes, identity).map(lambda _: True)).default_value(Ok(False))

    return grouped(entry).bind(removed)


def connected_viewer(identity: Identity, entry: bpy.types.SceneCompositorEffect, keyed_nodes: OwnedNodes, source: bpy.types.NodeSocket) -> Outcome[None]:
    """Connects and activates the prepared native source, retaining the old Viewer until linking succeeds."""
    tree = keyed_nodes.interface.tree
    viewer = keyed_nodes.nodes.get(VIEWER)
    stale = tuple(link for link in tree.links if link.to_node == viewer) if viewer is not None else ()
    with ExitStack() as rollback:
        placed = (
            Ok(viewer)
            if viewer is not None
            else tracked(rollback, tree.nodes.remove, created(tree, bpy.types.CompositorNodeViewer)).bind(lambda node: Mark(key=VIEWER).write(identity, node).map(lambda _: node))
        )
        return retained(
            placed.bind(
                lambda node: (
                    socket_at(node.inputs, "Image")
                    .bind(lambda target: tracked(rollback, tree.links.remove, linked_sockets(tree, source, target, verify_limits=False)))
                    .bind(lambda link: accumulated(Removed(item=old).applied(keyed_nodes, identity) for old in stale if old != link))
                    .map(lambda _: node)
                )
            ),
            rollback,
        ).bind(lambda node: written(entry, ("is_active",), value=True).bind(lambda _: written(tree.nodes, ("active",), node)).map(lambda _: None))


# --- [FIELDS]


def declared_fields(record: msgspec.Struct, /) -> Mapping[Key, tuple[FieldInfo, object]]:
    """Reads current fields and values in preorder, retaining declared union keys and excluding node content."""

    def fields(held: msgspec.Struct, lens: tuple[MemberDescriptorType, ...], parts: tuple[object, ...]) -> Iterator[tuple[Key, tuple[FieldInfo, object]]]:
        def declared(field: msgspec.structs.FieldInfo) -> Iterator[tuple[Key, tuple[FieldInfo, object]]]:
            name, annotation = field.name, field.type
            focused, keyed_path, val = (*lens, getattr(type(held), name)), (*parts, name), getattr(held, name)
            yield item_key(*keyed_path), (FieldInfo(lens=focused, annotation=annotation), val)
            match val:
                case msgspec.Struct() as inner if not isinstance(inner, Content):
                    cases_found = tuple(case for case in field_cases(annotation) if not issubclass(case, Content))
                    yield from fields(inner, focused, (*keyed_path, type(inner)) if len(cases_found) > 1 else keyed_path)
                case _:
                    pass

        return chain.from_iterable(map(declared, msgspec.structs.fields(type(held))))

    return MappingProxyType(dict(fields(record, (), ())))


def field_cases(annotation: object, /) -> tuple[type[msgspec.Struct], ...]:
    """Record classes a field type holds: its record class, or the cases of its union."""
    match field_form(annotation):
        case msgspec.inspect.StructType(cls=kind):
            return (kind,)
        case msgspec.inspect.UnionType(types=types):
            return tuple(member.cls for member in types if isinstance(member, msgspec.inspect.StructType))
        case _:
            return ()


def field_form(annotation: object, /) -> msgspec.inspect.Type:
    """Type node of a field type beneath the description metadata wrapping it."""
    match msgspec.inspect.type_info(annotation):
        case msgspec.inspect.Metadata(type=inner):
            return inner
        case info:
            return info


def field_choices(annotation: object, /) -> Option[Mapping[str, tuple[str, object]]]:
    """Values a field type offers by item identifier with their labels."""
    metadata = inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata
    hosted = next((held.prop for held in metadata if isinstance(held, Descriptor) and isinstance(held.prop, bpy.types.EnumProperty)), None)
    match hosted, field_form(annotation):
        case bpy.types.EnumProperty(enum_items=items), _:
            return Some({item.identifier: (item.name, item.identifier) for item in items})
        case _, msgspec.inspect.EnumType(cls=kind):
            return Some({member.name: (bpy.path.display_name(member.name.lower()), member) for member in kind})
        case _, msgspec.inspect.BoolType():
            return Some({str(val): (str(val), val) for val in (False, True)})
        case _, msgspec.inspect.LiteralType(values=values):
            return Some({str(held): (str(held), held) for held in values})
        case _, msgspec.inspect.UnionType(types=types) if len(kinds := field_cases(annotation)) > 1:
            none = (("None", ("None", None)),) if any(isinstance(member, msgspec.inspect.NoneType) for member in types) else ()
            return Some(dict((*none, *((kind.__name__, (MenuItem.of(kind).name, kind())) for kind in kinds))))
        case _, msgspec.inspect.UnionType(types=(msgspec.inspect.LiteralType(values=values), msgspec.inspect.NoneType())):
            return Some({"None": ("None", None), **{str(held): (str(held), held) for held in values}})
        case _:
            return NOTHING


def field_numeric(annotation: object, /) -> Option[Callable[[float], Value]]:
    """Conversion of an entered number into a field of an integer or float type."""
    match field_form(annotation):
        case msgspec.inspect.IntType():
            return Some(round)
        case msgspec.inspect.FloatType():
            return Some(float)
        case _:
            return NOTHING


# --- [DRAWING]


def node_editors(layout: bpy.types.UILayout, nodes: Iterable[bpy.types.Node], /) -> None:
    """Draws the curve and ramp editors of nodes holding a curve mapping or color ramp through the node's own input template."""

    def drawn(node: bpy.types.Node) -> None:
        column = layout.column()
        column.use_property_split = False
        column.label(text=node.label or node.bl_label)
        column.template_node_inputs(node)

    editable = (
        node for node in nodes if any(isinstance(prop, bpy.types.PointerProperty) and isinstance(prop.fixed_type, bpy.types.CurveMapping | bpy.types.ColorRamp) for prop in node.bl_rna.properties)
    )
    seq.iter(drawn)(editable)


def reached_input(identity: Identity, key: Key, context: bpy.types.Context) -> Option[Struct]:
    """Input of the scene's active entry at an item key."""
    return root_in(bpy.types.Scene, context).bind(lambda scene: option.of_optional(scene.compositor_effects.active)).bind(lambda entry: entry_input(identity, entry, key).to_option())


def scened_draw(struct: Callable[[bpy.types.Scene], Struct], draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws over the attachment group the entry's scene holds."""
    match holder.id_data:
        case bpy.types.Scene() as scene:
            draw(layout, struct(scene), context)
        case _:
            pass


# --- [COMPOSITION] ----------------------------------------------------------------------

READ: Final = ViewerRead()


@Operator.of(Saving, invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))), options=frozenset())
def save_effect(call: Call[Saving]) -> Outcome[Answer]:
    """Save active effect to user asset library."""
    chosen = call.properties
    group = rooted(bpy.types.Scene, call.context).bind(
        lambda scene: (
            option
            .of_optional(scene.compositor_effects.active)
            .bind(lambda entry: option.of_optional(entry.node_group))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active"))
        )
    )
    folder = rooted(bpy.types.Preferences, call.context).bind(
        lambda preferences: (
            option
            .of_optional(preferences.filepaths.asset_libraries.get(chosen.library))
            .map(lambda row: Path(row.path))
            .to_result_with(partial(Fault.of, Reason.ABSENT, preferences.filepaths.asset_libraries, member=chosen.library))
        )
    )

    def stored(mark: AssetMark, target_group: bpy.types.NodeTree, target_folder: Path) -> Outcome[Answer]:
        return (
            written(target_group, ("allow_usage_in_scene_compositor_effect",), value=True)
            .bind(lambda _: published(call.identity, target_folder, bpy.path.clean_name(target_group.name), ((target_group, mark),), kept=True))
            .map(lambda path: Done(notes=(("INFO", f"Saved {target_group.name} to {path}"),)))
        )

    return (
        catch(lambda: AssetMark(key=save_effect.key, catalog=chosen.catalog), exception=msgspec.ValidationError)()
        .map_error(partial(Fault.of, Reason.INVALID, chosen.catalog))
        .bind(lambda mark: joined(partial(stored, mark), group, folder))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "READ",
    "Arranger",
    "CompositorStripHolder",
    "EntryEditor",
    "FieldEdit",
    "FilePath",
    "Saving",
    "StripChoice",
    "StripHolder",
    "Strips",
    "ViewTarget",
    "Viewers",
    "inserted",
    "node_editors",
    "render_viewers_in",
    "save_effect",
    "sequencer_compositor_groups",
    "sequencer_node_editor_state",
    "viewer_image",
]
