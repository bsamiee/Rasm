"""Shader-library materials placed on objects as baked OpenPBR surfaces."""

from contextlib import ExitStack
from functools import partial
from pathlib import Path
from typing import Self, Unpack

import bpy
from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec
import numpy
from scipy.ndimage import gaussian_filter

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.snapshots.restoration import temporary
from rasm.materials.baking.positions import surface_domain, SurfaceDomain, SurfaceSpace
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.fields import REFERENCE_WHITE, SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.textures.materials.library import Design, Material, MaterialBake, TILE_TEXELS
from rasm.textures.materials.maps import MaterialMaps, PITCH

# --- [TYPES] ----------------------------------------------------------------------------


class Atlas(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh sampling choices shared by the shader compiler and the exchange writers."""

    uv_map: str = ""
    space: SurfaceSpace = SurfaceSpace.OBJECT
    texels: int | tuple[int, int] = TILE_TEXELS
    surroundings: float | None = None
    padding: int = 8
    pitch: float | None = None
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

    def bake(self, context: bpy.types.Context, surface: Material | Design, receiver: bpy.types.Object | None = None, /, **options: Unpack[MaterialBake]) -> Outcome["MappedMaterial"]:
        """Samples the receiving slot on evaluated geometry, or a repeating tile when no object is supplied."""
        padding = 0 if receiver is None else options.get("padding", self.padding)
        pitch = options.get("pitch", self.pitch)
        placement: MaterialBake = {**options, "padding": padding}
        bake = partial(surface.library.bake, surface, texels=self.shape, **placement)

        def mapped(maps: MaterialMaps, /, *, chart: str = "") -> MappedMaterial:
            return MappedMaterial(maps, msgspec.structs.replace(self, uv_map=chart, pitch=float(maps.metadata[PITCH]), padding=padding))

        if receiver is None:
            return (bake() if pitch is None else bake(pitch=pitch)).map(mapped)

        def sampled(domain: SurfaceDomain, /) -> Outcome[MappedMaterial]:
            here = partial(bake, positions=domain.positions, charts=domain.charts, pitch=domain.pitch if pitch is None else pitch)
            maps = here() if domain.mesh is None else here(mesh=domain.mesh)
            return maps.map(partial(mapped, chart=domain.uv_map))

        slot = receiver.active_material_index if receiver.material_slots else None
        return surface_domain(context, receiver, self.shape, uv_map=self.uv_map, space=self.space, material_index=slot, reach=self.surroundings).bind(sampled)


class MappedMaterial(msgspec.Struct, frozen=True, eq=False):
    """Surface planes with the resolved UV frame, spacing and displacement settings of the bake."""

    maps: MaterialMaps
    atlas: Atlas

    @property
    def periodic(self) -> bool:
        """Only a tile has no receiving UV chart."""
        return not self.atlas.uv_map

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Opens a surface without requiring the authoring library or its source images."""

        def placed(maps: MaterialMaps, /) -> Outcome[Self]:
            values = {"pitch" if name == PITCH else name.removeprefix("material:"): value for name, value in maps.metadata.items()}
            return (
                catch(msgspec.convert, exception=msgspec.ValidationError)({**values, "texels": maps.extent}, Atlas, strict=False)
                .map_error(partial(Fault.of, Reason.INVALID, path))
                .map(lambda atlas: cls(maps, atlas))
            )

        return MaterialMaps.read(path).bind(placed)

    def written(self, path: Path, /) -> Outcome[Path]:
        """Writes every baked plane and its sampling settings. The raster itself states its extent."""
        return self.maps.written(
            path,
            metadata={
                PITCH if key == "pitch" else f"material:{key}": value if isinstance(value, str) else msgspec.json.encode(value).decode()
                for key, value in msgspec.structs.asdict(self.atlas).items()
                if key != "texels" and value is not None
            },
        )

    def install(
        self,
        context: bpy.types.Context,
        receiver: bpy.types.Object | None = None,
        /,
        *,
        name: str,
        into: bpy.types.Material | None = None,
        uv_map: str = "",
        white_luminance: float = REFERENCE_WHITE,
        namespace: str = __name__,
    ) -> Outcome[bpy.types.Material]:
        """Binds the stored UVs or an explicit replacement. The mesh takes coarse relief and bump shading takes the remainder."""
        if (scene := context.scene) is None:
            return Error(Fault.of(Reason.ABSENT, context, member="scene"))
        unit = length_scale(scene.unit_settings)
        chart = uv_map or self.atlas.uv_map
        if receiver is not None and chart:
            data = receiver.evaluated_get(context.evaluated_depsgraph_get()).data
            if not isinstance(data, bpy.types.Mesh) or chart not in data.uv_layers:
                return Error(Fault.of(Reason.ABSENT, receiver, member=chart))
        pitch = self.atlas.pitch
        edge = 2.0 * pitch / unit if self.atlas.subdivided and pitch is not None and pitch > 0.0 else None
        geometry = gaussian_filter(self.maps["height"], (1.0, 1.0, 0.0), mode="wrap" if self.periodic else "nearest") if edge is not None else 0.0
        fields = SurfaceFields.from_maps(self.maps, uv_map=chart, name=name, white_luminance=white_luminance, padding=0, periodic=self.periodic, geometry_m=geometry)
        terms = fields.outputs(unit)

        def shaded(held: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
            with ExitStack() as rollback:
                assigned = Ok(None) if receiver is None else assign_material(rollback, receiver, held)
                applied = assigned.bind(
                    lambda _: install_surface(
                        held, terms["surface"], namespace, displacement=terms["displacement"], thickness=terms.get("thickness"), method="BUMP" if edge is None else "BOTH", scope=Some(rollback)
                    )
                )
                return commit(applied if receiver is None else applied.bind(lambda made: bpy_call(receiver, _diced, rollback, receiver, made, namespace, edge)), rollback)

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def baked_material(
    context: bpy.types.Context,
    surface: Material | Design,
    receiver: bpy.types.Object | None = None,
    /,
    *,
    into: bpy.types.Material | None = None,
    name: str | None = None,
    atlas: Atlas | None = None,
    white_luminance: float = REFERENCE_WHITE,
    namespace: str = __name__,
    **options: Unpack[MaterialBake],
) -> Outcome[bpy.types.Material]:
    """Bakes and installs the receiving slot or builds a repeating material without a receiver."""
    title = name or bpy.path.display_name(surface.substance.name)
    return (
        (atlas or Atlas())
        .bake(context, surface, receiver, **options)
        .bind(lambda mapped: mapped.install(context, receiver, into=into, name=title, white_luminance=white_luminance, namespace=namespace))
    )


def _diced(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, namespace: str, edge: float | None, /) -> bpy.types.Material:
    """Uses the finest spacing requested by any slot and keeps ownership across modifier renames."""
    key = property_identifier(namespace, "surface_displacement")
    lengths = (edge if held == material else held.get(key) for slot in receiver.material_slots if (held := slot.material) is not None)
    spacing = min((length for length in lengths if length is not None and length > 0.0), default=None)
    uid = receiver.get(key)
    modifier = next((item for item in receiver.modifiers if item.persistent_uid == uid and isinstance(item, bpy.types.SubsurfModifier)), None)
    match spacing:
        case None:
            if modifier is not None:
                receiver.modifiers.remove(modifier)
            receiver.pop(key, None)
        case distance:
            dicing = modifier or receiver.modifiers.new(material.name, "SUBSURF")
            if not isinstance(dicing, bpy.types.SubsurfModifier):
                raise TypeError(dicing)
            if modifier is None:
                scope.callback(receiver.modifiers.remove, dicing)
            basis = numpy.asarray(receiver.matrix_world.to_3x3(), dtype=numpy.float64)
            temporary(
                scope,
                dicing,
                subdivision_type="SIMPLE",
                uv_smooth="NONE",
                levels=0,
                use_adaptive_subdivision=True,
                adaptive_space="OBJECT",
                adaptive_object_edge_length=distance / numpy.linalg.norm(basis, ord=2),
            )
            receiver[key] = dicing.persistent_uid
    if edge is not None:
        material[key] = edge
    else:
        material.pop(key, None)
    return material


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Atlas", "MappedMaterial", "baked_material"]
