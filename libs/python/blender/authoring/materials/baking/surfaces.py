"""Materials baked over an object, and baked maps shown on one."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from typing import Self, Unpack

import bpy
from expression import Error, Ok, Some
import msgspec
import numpy
from scipy.ndimage import gaussian_filter

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.snapshots.restoration import temporary
from rasm.materials.baking.positions import surface_domain, SurfaceDomain, SurfaceSpace
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.fields import REFERENCE_WHITE, SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.surfaces.subdivision import subdivided
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materials.programs import RasterOptions, Tile

# --- [TYPES] ----------------------------------------------------------------------------


class BakeSettings(msgspec.Struct, frozen=True, kw_only=True):
    """How a material is sampled over an object.

    - `uv_map`: UV layer of the evaluated mesh, the active one where blank
    - `corner`: UV under the lower left corner, `(1, 0)` for UDIM tile 1002
    - `space`: Axes the material is patterned in
    - `texels`: Side of the image, or its rows and columns
    - `pitch`: Meters between texels, measured on the mesh where unstated
    - `padding`: Texels the edge of a chart extends into its gutter
    - `surroundings`: Meters within which the object and the scene shelter a texel, `None` for a bare object
    - `subdivided`: Whether the object divides to two texels when it renders, so relief shows in its outline
    """

    uv_map: str = ""
    corner: tuple[int, int] = (0, 0)
    space: SurfaceSpace = SurfaceSpace.OBJECT
    texels: int | tuple[int, int] = Tile().shape
    pitch: float | None = None
    padding: int = 8
    surroundings: float | None = None
    subdivided: bool = False

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns of the receiving UV square."""
        return (self.texels, self.texels) if isinstance(self.texels, int) else self.texels

    @property
    def draft(self) -> Self:
        """Reduces the working resolution while keeping the physical width fixed."""
        rows, columns = self.shape
        width = max(1, columns // 4)
        pitch = self.pitch * columns / width if self.pitch is not None else None
        return msgspec.structs.replace(self, texels=(max(1, round(rows * width / columns)), width), pitch=pitch)

    def domain(self, context: bpy.types.Context, receiver: bpy.types.Object, /, *, slot: int | None = None, attributes: Iterable[str] = ()) -> Outcome[SurfaceDomain]:
        """Finds the texels of an object as it renders, those of one material slot or of all, with the attributes painted on them."""
        return surface_domain(context, receiver, self.shape, uv_map=self.uv_map, space=self.space, slot=slot, corner=self.corner, reach=self.surroundings, attributes=attributes)

    def bake(self, domain: SurfaceDomain, surface: Design | Mapping[int, Design], /, *, channels: Iterable[str] | None = None, **options: Unpack[RasterOptions]) -> Outcome[MaterialMaps]:
        """Forms a design over a domain, or the design of each material slot by its index.

        Returns:
            One set of maps on the domain's UV layer, or a fault naming the slot without a design or what the design refused.
        """
        names = None if channels is None else tuple(channels)
        pitch = domain.pitch if self.pitch is None else self.pitch
        around = {} if domain.mesh is None else {"mesh": domain.mesh}
        placed: RasterOptions = {**options, "given": {**around, **options.get("given", {})}}

        def formed(design: Design, padding: int, slot: int | None = None, /) -> Outcome[MaterialMaps]:
            laid: RasterOptions = {"padding": padding, **placed}
            return design.program().bind(lambda program: program.raster(domain.atlas(pitch, slot), **laid)).bind(lambda raster: raster.maps(names))

        def by_slot(designs: Mapping[int, Design], /) -> Outcome[MaterialMaps]:
            present = tuple(int(number) - 1 for number in numpy.unique(domain.slots) if number)
            missing = tuple(slot for slot in present if slot not in designs)
            if missing:
                return Error(Fault.of(Reason.ABSENT, domain.receiver, member=f"a design for material slots {missing}"))
            parts = completed(formed(designs[slot], 0, slot).map(partial(lambda index, maps: (domain.slots == index + 1, maps), slot)) for slot in present)
            return parts.map(MaterialMaps.composed).map(lambda maps: maps.extended(options.get("padding", self.padding)))

        baked = formed(surface, self.padding) if isinstance(surface, Design) else by_slot(surface)
        return baked.map(lambda maps: msgspec.structs.replace(maps, uv_map=domain.uv_map, edge=2.0 * pitch if self.subdivided and pitch > 0.0 else None))


# --- [OPERATIONS] -----------------------------------------------------------------------


def install_maps(
    context: bpy.types.Context,
    maps: MaterialMaps,
    receiver: bpy.types.Object | None = None,
    /,
    *,
    name: str,
    into: bpy.types.Material | None = None,
    uv_map: str = "",
    every_slot: bool = False,
    white_luminance: float = REFERENCE_WHITE,
    namespace: str = __name__,
) -> Outcome[bpy.types.Material]:
    """Shows baked maps as a material, on the active slot of an object or on every slot.

    Maps on a UV layer follow it, or the layer `uv_map` names, and a tile repeats over it. Relief the
    maps want in the outline goes to the mesh, which divides when it renders, and the rest to shading.
    A material other objects also use is copied before it changes.

    Returns:
        The material, or a fault with every slot, modifier and material as it was.
    """
    if (scene := context.scene) is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    unit = length_scale(scene.unit_settings)
    chart = uv_map or maps.uv_map or ""
    if receiver is not None and chart:
        data = receiver.evaluated_get(context.evaluated_depsgraph_get()).data
        if not isinstance(data, bpy.types.Mesh) or chart not in data.uv_layers:
            return Error(Fault.of(Reason.ABSENT, receiver, member=chart))
    fields = SurfaceFields.from_maps(maps, uv_map=chart, name=name, white_luminance=white_luminance, padding=0, geometry_m=0.0 if maps.edge is None else _carried(maps))
    terms = fields.outputs(unit)

    def shaded(held: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        with ExitStack() as rollback:

            def assigned(target: bpy.types.Object, /) -> Outcome[None]:
                worn = assign_material(rollback, target, held)
                return worn.bind(lambda _: bpy_call(target, _spread, rollback, target, held)) if every_slot else worn

            surfaced = (Ok(None) if receiver is None else assigned(receiver)).bind(
                lambda _: install_surface(
                    held, terms["surface"], namespace, displacement=terms["displacement"], thickness=terms.get("thickness"), method="BUMP" if maps.edge is None else "BOTH", scope=Some(rollback)
                )
            )
            divided = surfaced if receiver is None else surfaced.bind(lambda _: subdivided(receiver, held, maps.edge, namespace, meters_per_unit=unit, scope=Some(rollback)))
            return commit(divided.map(lambda _: held), rollback)

    match into, receiver:
        case None, _:
            return build_id(bpy_call(name, bpy.data.materials.new, name), lambda made: emptied(made).bind(lambda _: shaded(made)))
        case bpy.types.Material(), bpy.types.Object(data=data) if (
            into.library is not None
            or into.users > 1 + into.use_fake_user
            or (data is not None and data.users > 1 and any(slot.link == "DATA" and slot.material == into for slot in receiver.material_slots))
        ):
            return build_id(copy_id(into), shaded)
        case bpy.types.Material(), _:
            return shaded(into)


def _spread(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, /) -> None:
    """Puts the material of the active slot on every other slot of one object alone."""
    for slot in receiver.material_slots:
        if slot.material != material:
            temporary(scope, slot, link="OBJECT", material=material)


def _carried(maps: MaterialMaps, /) -> Plane:
    """Height in meters left to the mesh, smoothed to what edges two texels long can follow."""
    return gaussian_filter(maps["height"], (1.0, 1.0, 0.0), mode="wrap" if maps.uv_map is None else "nearest")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BakeSettings", "install_maps"]
