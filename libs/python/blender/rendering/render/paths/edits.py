"""Text edits over the paths, item names and labels of File Output nodes."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from functools import partial
from itertools import chain, count
import re
from typing import Annotated, Final

import bpy
from expression import Error, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.render_jobs.outputs import stepped

# --- [VALUES] ---------------------------------------------------------------------------

EDITED: Final = Equals(
    descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=(bpy.types.CompositorNodeTree.__name__,)
) & Equals(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner="edit_tree", prop=bpy.types.ID.bl_rna.properties["is_editable"]))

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
    """Text of a node or of one of its items, as it is and as it is asked for."""

    node: bpy.types.Node
    owner: bpy.types.Node | bpy.types.NodeCompositorFileOutputItem
    member: str
    before: str
    requested: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def replace_in_paths(nodes: Iterable[bpy.types.Node], find: str, replacement: str, /, *, regex: bool = False, case: bool = False, scope: ExitStack | None = None) -> Outcome[int]:
    r"""Replaces text in the paths, item names and labels of File Output nodes, and in the labels of frames.

    Args:
        nodes: Nodes to edit. Those of another kind stay as they are.
        find: Text to look for.
        replacement: Text in its place, with groups as `\1` or `\g<name>` under `regex`.
        regex: Whether `find` is a Python regular expression.
        case: Whether upper and lower case have to match.
        scope: Scope that puts the texts back when it closes.

    Returns:
        How many texts changed, or the faults of a pattern or of a name Blender refused, which leave every node as it was.
    """
    return replacements(nodes, find, replacement, regex=regex, case=case).bind(partial(_renamed, scope))


def step_versions(nodes: Iterable[bpy.types.Node], offset: int = 1, /, *, scope: ExitStack | None = None) -> Outcome[int]:
    """Moves the version in the paths, item names and labels of File Output nodes, `v007` to `v008`, each keeping its digits.

    Returns:
        How many texts changed, or the faults of a name Blender refused, which leave every node as it was.
    """
    return _planned(nodes, lambda text: Ok(stepped(text, offset))).bind(partial(_renamed, scope))


def replacements(nodes: Iterable[bpy.types.Node], find: str, replacement: str, /, *, regex: bool, case: bool) -> Outcome[tuple[Rename, ...]]:
    """Returns each text a replacement changes, before anything is written."""
    insert: Callable[[re.Match[str]], str] = (lambda found: found.expand(replacement)) if regex else (lambda _: replacement)

    def substituted(pattern: re.Pattern[str], text: str) -> Outcome[Option[str]]:
        try:
            return Ok(Some(pattern.sub(insert, text)))
        except (IndexError, re.PatternError) as error:
            return Error(Fault.of(Reason.INVALID, replacement, error))

    return (
        catch(re.compile, exception=re.PatternError)(find if regex else re.escape(find), 0 if case else re.IGNORECASE)
        .map_error(partial(Fault.of, Reason.INVALID, find))
        .bind(lambda pattern: _planned(nodes, partial(substituted, pattern)))
    )


def _planned(nodes: Iterable[bpy.types.Node], transform: Callable[[str], Outcome[Option[str]]]) -> Outcome[tuple[Rename, ...]]:
    def texts(node: bpy.types.Node) -> Iterable[tuple[bpy.types.Node | bpy.types.NodeCompositorFileOutputItem, str]]:
        own = (prop.identifier for prop in rna_definition(node).properties if isinstance(prop, bpy.types.StringProperty) and (prop.is_path_supports_templates or prop.identifier == "label"))
        items = node.file_output_items if isinstance(node, bpy.types.CompositorNodeOutputFile) else ()
        return (*((node, member) for member in own), *((item, prop.identifier) for item in items for prop in option.of_optional(rna_definition(item).name_property).to_list()))

    return accumulated(
        transform(before).map(lambda changed: tuple(Rename(node=node, owner=owner, member=member, before=before, requested=text) for text in changed.to_list() if text != before))
        for node in nodes
        if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.NodeFrame)
        for owner, member in texts(node)
        for before in (getattr(owner, member),)
    ).map(lambda groups: tuple(chain.from_iterable(groups)))


def _renamed(scope: ExitStack | None, renames: tuple[Rename, ...]) -> Outcome[int]:
    """Writes every text, after giving each renamed item a name nothing has, so that two items can trade theirs."""
    taken = {
        *(text for rename in renames for text in (rename.before, rename.requested)),
        *(item.name for rename in renames if isinstance(rename.node, bpy.types.CompositorNodeOutputFile) for item in rename.node.file_output_items),
    }
    free = (next(name for number in count() if (name := f"{index}{'_' * number}") not in taken) for index in range(len(renames)))
    with ExitStack() as rollback:
        parted = accumulated(write(rename.owner, {rename.member: name}, scope=rollback) for rename, name in zip(renames, free, strict=True) if rename.owner is not rename.node)
        return commit(parted.bind(lambda _: accumulated(write(rename.owner, {rename.member: rename.requested}, scope=rollback) for rename in renames)).map(lambda _: len(renames)), rollback, scope)


# --- [COMMANDS]


def _answer(unchanged: str, changed: int) -> OperatorResult:
    return Finished(reports=(("INFO", f"Changed {changed} paths and names"),)) if changed else Cancelled(reason=unchanged)


@Operator.of(
    Replace,
    condition=EDITED,
    icon="FILE_REFRESH",
    invoke=Popup[Replace].dialog(
        partial(bpy.types.WindowManager.invoke_props_dialog, width=400),
        message=lambda call: replacements(call.context.selected_nodes, call.properties.find, call.properties.replace, regex=call.properties.regex, case=call.properties.case).map(
            lambda renames: "\n".join(f"{rename.node.name} · {rename.before} → {rename.requested}" for rename in renames)
        ),
        suppressible=True,
    ),
)
def output_replace(call: Call[Replace]) -> Outcome[OperatorResult]:
    """Replace text in selected paths, labels, and item names."""
    held = call.properties
    return replace_in_paths(call.context.selected_nodes, held.find, held.replace, regex=held.regex, case=held.case).map(partial(_answer, "No selected path holds find text"))


@Operator.of(
    Bump,
    condition=EDITED
    & Equals(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner="edit_tree.nodes", prop=bpy.types.Nodes.bl_rna.properties["active"]), accepted=(bpy.types.CompositorNodeOutputFile.__name__,)),
    options=frozenset({"UNDO_GROUPED"}),
    undo_group="output_version",
)
def output_version(call: Call[Bump]) -> Outcome[OperatorResult]:
    """Move version tokens in active File Output node."""
    return step_versions(option.of_optional(call.context.active_node).to_list(), call.properties.offset).map(partial(_answer, "No version token in node paths"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["output_replace", "output_version", "replace_in_paths", "step_versions"]
