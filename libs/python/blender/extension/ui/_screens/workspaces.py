"""Owned workspaces and their deferred activation."""

from contextlib import ExitStack
from functools import partial
from pathlib import Path
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, Fault, Outcome, Reason

from ...commands.operators import called, Operation
from ...data._ids.ownership import kept_block, Ownership, Saved
from ...data._ids.store import Handle
from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions, Startup
from ...data._lifecycle.reports import Refusal
from ...data._rna.descriptors import written
from ...files._libraries import blocks_loaded

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class _Activation(msgspec.Struct, frozen=True, kw_only=True):
    """Deferred workspace switch with prior workspace, running the setup's tab reorder operator and tool once it applies."""

    window: bpy.types.Window
    target: Handle[bpy.types.WorkSpace]
    prior: Handle[bpy.types.WorkSpace]
    setup: "WorkspaceSetup"

    def advanced(self) -> Outcome[Option[Self]]:
        """Returns switch while pending, Nothing after a user switch or once the switch applied and its reorder and tool ran."""
        match self.window.workspace.session_uid:
            case shown if shown == self.target.uid:
                calls = (*((order, {}) for order in self.setup.order.to_list()), *((bpy.ops.wm.tool_set_by_id, {"name": name, "space_type": space}) for name, space in self.setup.tool.to_list()))
                return accumulated(called(operator, values, override=Some(bpy.context.temp_override(window=self.window))) for operator, values in calls).map(lambda _: NOTHING)
            case shown:
                return self.target.resolve().map(lambda _: Some(self)) if shown == self.prior.uid else Ok(NOTHING)

    def reverted(self) -> Outcome[None]:
        """Requests prior workspace, applied next pass, fault once it no longer resolves."""
        return self.prior.resolve().bind(lambda workspace: written(self.window, ("workspace",), workspace)).map(lambda _: None)


class WorkspaceSetup(msgspec.Struct, frozen=True, kw_only=True):
    """Saved copy of a source workspace, from the open file or appended from `library`, with mode, scene pin, add-on filter, tab reorder operator, and the tool its mode starts with as the idname and toolbar space `wm.tool_set_by_id` takes."""

    # --- [STATE]

    key: Key
    name: str
    source: str
    library: Option[Path] = NOTHING
    mode: "Option[rna_enums.WorkspaceObjectModeItems]" = NOTHING
    use_pin_scene: Option[bool] = NOTHING
    owners: Option[tuple[str, ...]] = NOTHING
    order: Option[Operation] = NOTHING
    tool: "Option[tuple[str, rna_enums.SpaceTypeItems]]" = NOTHING

    # --- [REGISTRATION]

    @property
    def ownership(self) -> Ownership[bpy.types.WorkSpace]:
        """Workspace ownership, fake user keeping screens and marks in saved file."""
        return Ownership(kind=bpy.types.WorkSpace, key=self.key, saved=Saved.ALWAYS)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Declares ownership and add-on filters applied after registration and every file load."""
        return (self.ownership, *(Startup(body=partial(self.filtered, identity)) for _ in self.owners.to_list()))

    # --- [FILTERING]

    def _configure(self, identity: Identity, workspace: bpy.types.WorkSpace) -> None:
        """Enables add-on filter with declared owners, keeping user owners."""
        match self.owners:
            case Some(extra):
                present = {entry.name for entry in workspace.owner_ids}
                missing = (owner for owner in dict.fromkeys((identity.package, *extra)) if owner not in present)

                def add(name: str) -> None:
                    workspace.owner_ids.new(name)

                seq.iter(add)(missing)
                workspace.use_filter_by_owner = True
            case _:
                pass

    def filtered(self, identity: Identity) -> Outcome[None]:
        """Applies add-on filter to owned workspaces."""
        seq.iter(partial(self._configure, identity))(workspace for workspace, _ in self.ownership.held(identity))
        return Ok(None)

    # --- [CREATION]

    def made(self, identity: Identity) -> Outcome[bpy.types.WorkSpace]:
        """Returns owned workspace, a refused copy removed with its screens."""

        def declared(workspace: bpy.types.WorkSpace) -> Outcome[bpy.types.WorkSpace]:
            """Names the copy and writes declared object mode and scene pin."""
            return (
                catch(workspace.rename, exception=RuntimeError)(self.name, mode="NEVER")
                .map_error(partial(Fault.of, Refusal.REFUSED, workspace))
                .bind(
                    lambda _: accumulated((
                        *(written(workspace, ("object_mode",), mode) for mode in self.mode.to_list()),
                        *(written(workspace, ("use_pin_scene",), pinned) for pinned in self.use_pin_scene.to_list()),
                    ))
                )
                .map(lambda _: workspace)
            )

        with ExitStack() as screens:

            def copied(workspace: bpy.types.WorkSpace) -> Outcome[bpy.types.WorkSpace]:
                """Holds removal of the copy's screens, removing the copy itself on a naming or declared-member refusal."""
                screens.callback(bpy.data.batch_remove, ids=tuple(workspace.screens))
                return kept_block(Ok(workspace), declared)

            def built() -> Outcome[bpy.types.WorkSpace]:
                """Appends the source workspace from the library, or copies it from the open file, with no layout switch."""
                return (
                    self.library
                    .map(lambda path: blocks_loaded(path, bpy.types.WorkSpace, (self.source,)).map(lambda blocks: Block.of_seq(blocks).try_head()))
                    .default_with(lambda: Ok(option.of_optional(bpy.data.workspaces.get(self.source)).bind(lambda source: option.of_optional(source.copy()))))
                    .bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.workspaces, member=self.source)))
                    .bind(copied)
                )

            def configured(workspace: bpy.types.WorkSpace) -> bpy.types.WorkSpace:
                self._configure(identity, workspace)
                screens.pop_all()
                return workspace

            return self.ownership.made(identity, built).map(configured)

    def activated(self, identity: Identity, window: bpy.types.Window) -> Outcome[_Activation]:
        """Requests switch to owned workspace."""

        def switched(workspace: bpy.types.WorkSpace) -> _Activation:
            """Takes handles before requesting switch."""
            activation = _Activation(window=window, target=Handle.of(workspace), prior=Handle.of(window.workspace), setup=self)
            window.workspace = workspace
            return activation

        return Error(Fault.of(Reason.UNMET, window, member="workspace event loop")) if bpy.app.background or window.screen.is_temporary else self.made(identity).map(switched)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WorkspaceSetup"]
