"""Draw environment controls for native world ray slots."""

import bpy
from expression.collections import seq
from rasm.nodes.interfaces.controls import item_key

from rasm.addons.addon import Addon
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.panels import Panel
from rasm.lights.worlds.atmosphere import SKY_DEFAULT, SKY_FIELDS, SOLAR_ANGLES
from rasm.lights.worlds.backdrops import Backdrop, BackdropSource, RaySlot
from rasm.records.names import label

# --- [OPERATIONS] -----------------------------------------------------------------------


def backdrop_panel(member: DataPath, /) -> Panel:
    """Draws controls for the ray slot named by the backdrop member."""
    field = member.path
    return Panel(key=item_key("environment", field), title="Reflection" if field == RaySlot.GLOSSY.name.lower() else label(field), items=(_draw_backdrop,), data=member, default_closed=True)


def _draw_backdrop(layout: bpy.types.UILayout, _context: bpy.types.Context, holder: BpyStruct, _addon: Addon, /) -> None:
    if not isinstance(holder, Backdrop):
        return
    seq.iter(lambda member: layout.prop(holder, member))(("source", "strength", "tint", "use_temperature", *(("temperature",) if holder.use_temperature else ())))
    match BackdropSource.__members__.get(holder.source):
        case BackdropSource.COLOR:
            layout.prop(holder, "color")
        case BackdropSource.GRADIENT:
            seq.iter(lambda member: layout.prop(holder, member))(("bottom", "top"))
        case BackdropSource.HDRI | BackdropSource.IMAGE as source:
            layout.template_ID(holder, "image", open="image.open")
            if holder.image is None:
                layout.template_filepath(holder, "path")
            fields = ("projection", "use_sun", "heading" if holder.use_sun else "rotation") if source is BackdropSource.HDRI else ("use_alpha",)
            seq.iter(lambda member: layout.prop(holder, member))(fields)
        case None:
            layout.prop(holder, "use_sun")
            pose = frozenset((*SOLAR_ANGLES, "sun_direction"))
            disc = frozenset(name for name, reachable in (("sun_size", holder.use_sun), ("sun_intensity", False)) if not holder.sky.sun_disc and not reachable)
            hidden = disc | (pose if holder.use_sun else frozenset())
            fields = SKY_FIELDS[holder.sky_model.default_value(SKY_DEFAULT)]
            seq.iter(lambda member: layout.prop(holder.sky, member))(member for member in fields if member not in hidden)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
