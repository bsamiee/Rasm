"""Native File Output path and label edits."""

from collections.abc import Callable, Iterable
from functools import partial
from itertools import chain, count
import re
from typing import Annotated, Final

import bpy
from expression import Error, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Suppressible
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Answer, tallied, Unchanged
from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna_definition
from rasm.datablocks.rna.writes import written
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.render_jobs.outputs import stepped

# --- [VALUES] ---------------------------------------------------------------------------

EDITED: Final = Setting(
    descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=(bpy.types.CompositorNodeTree.__name__,)
) & Setting(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner=("edit_tree",), prop=bpy.types.ID.bl_rna.properties["is_editable"]))

# --- [TYPES] ----------------------------------------------------------------------------


class Replace(bpy.types.PropertyGroup):
    """Pattern, replacement text, regex mode, and case sensitivity."""

    find: Annotated[str, bpy.props.StringProperty(name="Find", description="Text to find in selected paths, labels, and item names")]
    replace: Annotated[str, bpy.props.StringProperty(name="Replace", description=r"Replacement, regex groups as \1 or \g<name>")]
    regex: Annotated[bool, bpy.props.BoolProperty(name="Regular Expression", description="Read Find as a Python regular expression")]
    case: Annotated[bool, bpy.props.BoolProperty(name="Match Case", description="Match upper and lower case as written")]


class Bump(bpy.types.PropertyGroup):
    """Version-token offset."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Versions each token moves by", default=1)]


class Rename(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Native string owner with its original and requested text."""

    node: bpy.types.Node
    owner: bpy.types.Node | bpy.types.NodeCompositorFileOutputItem
    prop: bpy.types.StringProperty
    before: str
    requested: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def planned_edits(node: bpy.types.CompositorNodeOutputFile | bpy.types.NodeFrame, transform: Callable[[str], Outcome[Option[str]]]) -> Outcome[tuple[Rename, ...]]:
    """Plans original requests for native node strings and File Output item names."""
    texts = tuple(prop for prop in rna_definition(node).properties if isinstance(prop, bpy.types.StringProperty) and (prop.is_path_supports_templates or prop.identifier == "label"))
    items = tuple(
        (item, prop) for item in (node.file_output_items if isinstance(node, bpy.types.CompositorNodeOutputFile) else ()) for prop in option.of_optional(rna_definition(item).name_property).to_list()
    )
    return accumulated(
        transform(before).map(lambda changed: tuple(Rename(node=node, owner=owner, prop=prop, before=before, requested=request) for request in changed.to_list()))
        for owner, prop in (*((node, prop) for prop in texts), *items)
        for before in (getattr(owner, prop.identifier),)
    ).map(lambda groups: tuple(chain.from_iterable(groups)))


def planned_replacements(nodes: Iterable[bpy.types.Node], properties: Replace) -> Outcome[tuple[Rename, ...]]:
    """Plans every string edit before writes."""
    replacement = properties.replace

    insert: Callable[[re.Match[str]], str] = (lambda found: found.expand(replacement)) if properties.regex else (lambda _: replacement)

    def substituted(pattern: re.Pattern[str], text: str) -> Outcome[Option[str]]:
        try:
            changed = pattern.sub(insert, text)
        except (IndexError, re.PatternError) as error:
            return Error(Fault.of(Reason.INVALID, replacement, error))
        return Ok(Some(changed).filter(lambda value: value != text))

    return (
        catch(re.compile, exception=re.PatternError)(properties.find if properties.regex else re.escape(properties.find), 0 if properties.case else re.IGNORECASE)
        .map_error(partial(Fault.of, Reason.INVALID, properties.find))
        .bind(lambda pattern: accumulated(planned_edits(node, partial(substituted, pattern)) for node in nodes if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.NodeFrame)))
        .map(lambda groups: tuple(chain.from_iterable(groups)))
    )


def applied_renames(renames: tuple[Rename, ...], unmatched: str) -> Outcome[Answer]:
    """Writes original requests after freeing renamed items for swaps, unchanged when every request matches its current text."""
    match tuple(rename for rename in renames if rename.requested != rename.before):
        case ():
            return Ok(Unchanged(reason=unmatched))
        case changed:
            taken = {
                *(rename.before for rename in changed),
                *(rename.requested for rename in changed),
                *(item.name for rename in changed if isinstance(rename.node, bpy.types.CompositorNodeOutputFile) for item in rename.node.file_output_items),
            }

            def reported(writes: tuple[Outcome[object], ...]) -> Outcome[Answer]:
                return tallied(writes, (("INFO", f"Requested {len(changed)} fields across {len({rename.node.name for rename in changed})} nodes"),))

            return accumulated(
                written(rename.owner, (rename.prop.identifier,), next(f"{index}{'_' * number}" for number in count() if f"{index}{'_' * number}" not in taken))
                for index, rename in enumerate(changed)
                if rename.owner is not rename.node
            ).bind(lambda _: reported(tuple(written(rename.owner, (rename.prop.identifier,), rename.requested) for rename in changed)))


@Operator.of(
    Replace,
    condition=Some(EDITED),
    icon=Some("FILE_REFRESH"),
    invoke=Some(
        Suppressible[Replace](
            message=lambda context, properties: planned_replacements(context.selected_nodes, properties).map(
                lambda renames: "\n".join(f"{rename.node.name} · {rename.before} → {rename.requested}" for rename in renames)
            ),
            dialog=partial(bpy.types.WindowManager.invoke_props_dialog, width=400),
        )
    ),
)
def output_replace(call: Call[Replace]) -> Outcome[Answer]:
    """Replace text in selected paths, labels, and item names."""
    return planned_replacements(call.context.selected_nodes, call.properties).bind(lambda renames: applied_renames(renames, "No selected path holds find text"))


@Operator.of(
    Bump,
    condition=Some(
        EDITED
        & Setting(
            descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner=("edit_tree", "nodes"), prop=bpy.types.Nodes.bl_rna.properties["active"]),
            accepted=(bpy.types.CompositorNodeOutputFile.__name__,),
        )
    ),
    options=frozenset({"UNDO_GROUPED"}),
    undo_group=Some("output_version"),
)
def output_version(call: Call[Bump]) -> Outcome[Answer]:
    """Move version tokens in active File Output node."""
    match call.context.active_node:
        case bpy.types.CompositorNodeOutputFile() as node:
            return planned_edits(node, lambda text: Ok(stepped(text, call.properties.offset))).bind(lambda renames: applied_renames(renames, "No version token in node paths"))
        case _:
            return Error(Fault.of(Reason.ABSENT, "bpy.context", member="active_node"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bump", "Rename", "Replace", "applied_renames", "output_replace", "output_version", "planned_edits", "planned_replacements"]
