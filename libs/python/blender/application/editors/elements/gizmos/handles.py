"""Place point and orthogonal transform handles in editor space."""

from collections.abc import Callable, Mapping
from typing import Literal

import bpy
from expression import Ok, Option, Some
import mathutils
from rasm.editors.resources.theme import display_color

from rasm.addons.commands.placements import Placement
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import assign
from rasm.editors.elements.gizmos.groups import Gizmo, OperatorSlots
from rasm.editors.elements.gizmos.targets import TargetHandler
from rasm.records.faults import accumulated, Fault, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def point_handle[S](
    bind: TargetHandler[S], *, size: float, origin: Callable[[S], tuple[float, float]] | None = None, style: Literal["RING_2D", "CROSS_2D"] = "RING_2D", snap: bool = False
) -> Gizmo[S]:
    """Moves an absolute world point in a 3D view or a region-pixel offset from a 2D editor origin."""
    world = origin is None
    identity = Ok(Some(mathutils.Matrix.Identity(4).freeze()))
    return Gizmo(
        kind="GIZMO_GT_move_3d",
        place=(lambda _: identity) if origin is None else lambda state: Ok(Some(mathutils.Matrix.Translation((*origin(state), 0.0)))),
        bind=bind,
        properties={"scale_basis": size, "draw_style": style, "draw_options": {"ALIGN_VIEW"} if world else set(), "use_snap": world and snap, "use_draw_modal": True},
    )


def transform_handles[S](frame: Callable[[S], Outcome[Option[mathutils.Matrix]]], *, size: float = 1.0) -> tuple[Gizmo[S], ...]:
    """Native axial translate, rotate, and scale handles about an orthonormal world-space frame."""

    def part(axis: int, kind: str, operator: OperatorFunction, settings: Mapping[str, OperatorValue], style: Mapping[str, object]) -> Gizmo[S]:
        forward = mathutils.Vector(tuple(float(index == axis) for index in range(3)))
        facing = forward.to_track_quat("Z", "Y")

        def orient(matrix: mathutils.Matrix) -> mathutils.Matrix:
            return mathutils.Matrix.LocRotScale(matrix.translation.to_tuple(), matrix.to_quaternion() @ facing, None)

        def placed(snapshot: S) -> Outcome[Option[mathutils.Matrix]]:
            return frame(snapshot).map(lambda held: held.map(orient))

        def prepare(_context: bpy.types.Context, _gizmo: bpy.types.Gizmo, snapshot: S, operators: OperatorSlots) -> Outcome[None]:
            def configure(matrix: mathutils.Matrix) -> Outcome[None]:
                native = operators[0]
                return accumulated(
                    assign(native, member, value).map_error(lambda error: Fault.of(BlenderReason.REFUSED, operator, error, member=member))
                    for member, value in (
                        ("orient_matrix", matrix.to_quaternion().to_matrix()),
                        *((("center_override", matrix.translation),) if "center_override" in rna_definition(native).properties else ()),
                    )
                ).map(lambda _: None)

            return frame(snapshot).bind(lambda held: held.map(configure).default_value(Ok(None)))

        return Gizmo(
            kind=kind,
            place=placed,
            bind=(Placement(operator, {"constraint_axis": tuple(index == axis for index in range(3)), "release_confirm": True, **settings}),),
            properties={"scale_basis": size, "use_draw_modal": True, "use_tooltip": True, **style},
            role=lambda ui: ((*display_color((ui.axis_x, ui.axis_y, ui.axis_z)[axis])[:3], 0.65), (ui.axis_x, ui.axis_y, ui.axis_z)[axis]),
            prepare=Some(prepare),
        )

    return tuple(
        part(axis, kind, operator, settings, style)
        for axis, direction in enumerate(("X", "Y", "Z"))
        for kind, operator, settings, style in (
            ("GIZMO_GT_arrow_3d", bpy.ops.transform.translate, {}, {"length": 1.25}),
            ("GIZMO_GT_dial_3d", bpy.ops.transform.rotate, {"orient_axis": direction}, {}),
            ("GIZMO_GT_arrow_3d", bpy.ops.transform.resize, {}, {"length": 0.65, "draw_style": "BOX"}),
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["transform_handles"]
