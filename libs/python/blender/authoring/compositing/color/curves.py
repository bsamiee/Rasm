"""Curves and color ramps artists draw on an effect, read by compositor nodes and marked at measured values."""

from collections.abc import Mapping, Sequence
from functools import partial
from itertools import starmap
from typing import Final

import bpy
from expression import Some
import msgspec

from rasm.datablocks.rna.structs import find_struct
from rasm.nodes.expressions.values import clamp, combine_color, elementwise, Expr, Input, math
from rasm.nodes.expressions.zones import Closure
from rasm.nodes.settings.curves import ColorRamp, CurvePoints, Handle
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

SEAM: Final = 1.0 / 12.0
NEAREST: Final = 1.0 / 256.0

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def curve(shape: Input[CurvePoints], value: Input, /) -> Expr:
    """Passes a value or a color through a curve, whether the closure of its socket or the points themselves."""
    match shape:
        case Expr():
            held = {"Value": value if isinstance(value, Expr) else elementwise("ADD", value, 0.0)}
            return Closure(value=shape, arguments=held, results=held)(held)["Value"]
        case CurvePoints(closure_type="FLOAT_CURVE"):
            return Expr(kind=bpy.types.ShaderNodeFloatCurve, inputs=(("Factor", 1.0), ("Value", value)), content=Some(shape))
        case CurvePoints(closure_type="RGB_CURVES"):
            return Expr(kind=bpy.types.CompositorNodeCurveRGB, inputs=(("Image", value),), content=Some(shape), socket="Image", socket_type=bpy.types.NodeSocketColor)
        case _:
            raise TypeError(shape)


def ramp(shape: Input[ColorRamp], position: Input[float], /) -> Expr:
    """Returns the color a ramp has at a position, whether the closure of its socket or the stops themselves."""
    match shape:
        case Expr():
            taken: Mapping[str, Input[float]] = {"Value": 0.0}
            return Closure(value=shape, arguments=taken, results={"Value": combine_color(0.0, 0.0, 0.0)})({"Value": position})["Value"]
        case ColorRamp():
            return shape.node(position)


def periodic(shape: Input[CurvePoints], turn: Expr, /) -> Expr:
    """Reads a curve over one turn, its two ends led to their mean height so that the turn closes without a step."""
    start, end = curve(shape, 0.0), curve(shape, 1.0)
    mean = (start + end) * 0.5

    def near(distance: Expr) -> Expr:
        share = clamp(1.0 - distance / SEAM)
        return share * share * (3.0 - share * 2.0)

    return curve(shape, turn) + (mean - start) * near(turn) + (mean - end) * near(math("SUBTRACT", 1.0, turn))


# --- [EDITING]


def mark_curves(owner: GroupUser, namespace: str, places: Mapping[Identifier, Sequence[Sequence[float]]], /) -> Outcome[bool]:
    """Adds a point at each place of each curve an owner shows, on the curve as it stands, so the picture stays until a point moves.

    `places` holds one row of positions per curve of a control. A place beside a point gets none.

    Returns:
        Whether any point was added.
    """

    def marked(rows: Sequence[Sequence[float]], mapping: bpy.types.CurveMapping, held: CurvePoints) -> CurvePoints:
        mapping.initialize()
        handles: tuple[tuple[Handle, ...], ...] = tuple((held.handle,) * len(points) for points in held.maps) if isinstance(held.handle, str) else held.handle
        added = (
            tuple(((place, mapping.evaluate(native, place)), "AUTO") for place in row if all(abs(place - at) > NEAREST for at, _ in points))
            for native, points, row in zip(mapping.curves, held.maps, rows, strict=False)
        )
        grown = tuple(sorted((*zip(points, modes, strict=True), *new)) for points, modes, new in zip(held.maps, handles, added, strict=True))
        return msgspec.structs.replace(held, maps=tuple(tuple(point for point, _ in row) for row in grown), handle=tuple(tuple(mode for _, mode in row) for row in grown))

    def written(keys: KeyedTree) -> Outcome[bool]:
        def changed(key: Identifier, rows: Sequence[Sequence[float]]) -> Outcome[tuple[Identifier, CurvePoints]]:
            holder = keys.bound(owner, key)
            return (
                combined(holder.bind(lambda held: find_struct(held, bpy.types.CurveMapping)), holder.bind(lambda held: CurvePoints.read(held, keys.closures.get(keys.native(key)))))
                .map(partial(marked, rows))
                .map(lambda found: (key, found))
            )

        return accumulated(starmap(changed, places.items())).bind(lambda found: keys.write(owner, dict(found)))

    return KeyedTree.used_by(owner, namespace).bind(written)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["curve", "mark_curves", "periodic", "ramp"]
