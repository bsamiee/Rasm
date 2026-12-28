"""Asset library publication for a scene compositor effect."""

from functools import partial
from pathlib import Path
from typing import Annotated

import bpy
from expression import Error, Ok, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Answer, Done
from rasm.blend_files.assets.metadata import AssetMark
from rasm.blend_files.assets.publishing import published
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import written
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


def asset_libraries(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """User asset library items of the context preferences."""
    return enum_items(
        tuple(
            (row.name, row.name, row.path)
            for preferences in option.of_optional(context).bind(lambda held: option.of_optional(held.preferences)).to_list()
            for row in preferences.filepaths.asset_libraries
            if isinstance(row, bpy.types.PreferencesAssetLibrary)
        )
    )


class Saving(bpy.types.PropertyGroup):
    """User asset library and catalog for active effect group."""

    library: Annotated[str, bpy.props.EnumProperty(name="Library", items=asset_libraries)]
    catalog: Annotated[str, bpy.props.StringProperty(name="Catalog", default="Effects")]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Saving, invoke=Some(Popup.dialog()), options=frozenset())
def save_effect(call: Call[Saving]) -> Outcome[Answer]:
    """Save active effect to user asset library."""
    chosen = call.properties
    group = context_member(call.context, bpy.types.Scene).bind(
        lambda scene: (
            option
            .of_optional(scene.compositor_effects.active)
            .bind(lambda entry: option.of_optional(entry.node_group))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active"))
        )
    )
    folder = context_member(call.context, bpy.types.Preferences).bind(
        lambda preferences: (
            option
            .of_optional(preferences.filepaths.asset_libraries.get(chosen.library))
            .map(lambda row: Path(row.path))
            .to_result_with(partial(Fault.of, Reason.ABSENT, preferences.filepaths.asset_libraries, member=chosen.library))
        )
    )

    def stored(mark: AssetMark, target_group: bpy.types.NodeTree, target_folder: Path) -> Outcome[Answer]:
        identity, name = call.identity, target_group.name
        completed: list[Path] = []

        def finished(result: Outcome[Path]) -> None:
            match result:
                case Ok(path):
                    completed.append(path)
                    identity.telemetry.logger.info("Published compositor effect", effect=name, path=str(path))
                case Error(faults):
                    identity.telemetry.logged(faults)

        return (
            written(target_group, ("allow_usage_in_scene_compositor_effect",), value=True)
            .bind(lambda _: published(identity, target_folder, bpy.path.clean_name(name), ((target_group, mark),), kept=True, finished=finished))
            .map(lambda path: Done(notes=(("INFO", f"{'Saved' if completed else 'Publishing'} {name} to {path}"),)))
        )

    return (
        catch(lambda: AssetMark(key=save_effect.key, catalog=chosen.catalog), exception=msgspec.ValidationError)()
        .map_error(partial(Fault.of, Reason.INVALID, chosen.catalog))
        .bind(lambda mark: combined(group, folder).bind(partial(stored, mark)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Saving", "asset_libraries", "save_effect"]
