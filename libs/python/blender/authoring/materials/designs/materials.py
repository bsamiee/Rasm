"""The design a material keeps, and how it lies on the object that wears it."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from typing import Annotated, Final, Literal

import bpy
from expression import Error, Ok, option
from mathutils import Euler, Vector
import msgspec
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.positions import SurfaceDomain
from rasm.materials.baking.surfaces import BakeSettings, PlacedDesign
from rasm.materials.designs.sources import Receiver
from rasm.materials.designs.trees import DesignTree
from rasm.materials.slots import assign_material
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.programs import Raster, RasterOptions, Tile

# --- [VALUES] ---------------------------------------------------------------------------

ATTRIBUTE: Final = "material_design"

# --- [TYPES] ----------------------------------------------------------------------------


def heard(_design: bpy.types.PropertyGroup, _context: bpy.types.Context) -> None:
    """Has Blender tell of a value a script writes, as it does of one set in a panel, and relate what a pointer reaches."""


class MaterialDesign(bpy.types.PropertyGroup):
    """The design of a material, and how it lies on the object that wears it, as `material.material_design`."""

    tree: Annotated[
        bpy.types.NodeTree | None,
        bpy.props.PointerProperty(name="Design", description="Stages and fields that form the material", type=bpy.types.NodeTree, poll=lambda _owner, tree: isinstance(tree, DesignTree), update=heard),
    ]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="Blank uses the active UV map", update=heard)]
    space: Annotated[
        Literal["OBJECT", "WORLD"],
        bpy.props.EnumProperty(
            name="Coordinates",
            items=enum_items((("OBJECT", "Object", "The pattern moves with the object"), ("WORLD", "World", "The pattern runs on from one object to the next"))),
            default="OBJECT",
            update=heard,
        ),
    ]
    origin: Annotated[Vector, bpy.props.FloatVectorProperty(name="Origin", subtype="TRANSLATION", size=3, update=heard)]
    rotation: Annotated[Euler, bpy.props.FloatVectorProperty(name="Rotation", subtype="EULER", size=3, update=heard)]
    columns: Annotated[int, bpy.props.IntProperty(name="Columns", min=16, soft_min=256, soft_max=8192, max=16384, default=Tile().shape[1], update=heard)]
    rows: Annotated[int, bpy.props.IntProperty(name="Rows", description="Zero uses the number of columns", min=0, soft_max=8192, max=16384, update=heard)]
    pitch: Annotated[float, bpy.props.FloatProperty(name="Pitch", description="Distance per texel, zero measures it from the UV map", min=0.0, subtype="DISTANCE", precision=6, update=heard)]
    margin: Annotated[int, bpy.props.IntProperty(name="Margin", description="Texels extended past the edges of the UV map", min=0, default=BakeSettings().padding, update=heard)]
    use_surroundings: Annotated[bool, bpy.props.BoolProperty(name="Surroundings", description="Let wear follow the object's own form and the scene around it", update=heard)]
    surroundings: Annotated[
        float, bpy.props.FloatProperty(name="Reach", description="Distance within which the object and the scene hide the sky", min=0.001, soft_max=2.0, default=0.25, subtype="DISTANCE", update=heard)
    ]
    excluded: Annotated[
        bpy.types.Collection | None,
        bpy.props.PointerProperty(name="Leave Out", description="Objects that hide no sky from this one, such as scaffolding or people", type=bpy.types.Collection, update=heard),
    ]
    use_adaptive_subdivision: Annotated[
        bool, bpy.props.BoolProperty(name="Adaptive Subdivision", description="Dice the object to two texels when it renders, so relief shows in its outline", update=heard)
    ]
    use_live: Annotated[bool, bpy.props.BoolProperty(name="Live", description="Show each change on the active object as it is made", default=True)]
    formed: Annotated[str, bpy.props.StringProperty(description="Bake the material shows, blank for none", options={"HIDDEN"})]
    in_place: Annotated[bool, bpy.props.BoolProperty(description="Whether the next bake goes into the same images", options={"HIDDEN"})]

    # --- [LOOKUP]

    @classmethod
    def of(cls, material: bpy.types.Material, /) -> Outcome["MaterialDesign"]:
        """Reads the design settings of a material, or answers a fault where no enabled extension offers designs."""
        held = getattr(material, ATTRIBUTE, None)
        return Ok(held) if isinstance(held, MaterialDesign) else Error(Fault.of(Reason.ABSENT, material, "No enabled extension offers material designs", member=ATTRIBUTE))

    @classmethod
    def active(cls, context: bpy.types.Context, /) -> Outcome["MaterialDesign"]:
        """Reads the design of the material an editor shows, or of the active object's material."""
        shown = getattr(context, "material", None)
        material = shown if isinstance(shown, bpy.types.Material) else context.active_object.active_material if context.active_object is not None else None
        return option.of_optional(material).to_result_with(lambda: Fault.of(Reason.ABSENT, context, member="active material")).bind(cls.of)

    @property
    def material(self) -> bpy.types.Material:
        """The material that holds the design."""
        if not isinstance(self.id_data, bpy.types.Material):
            raise TypeError(self.id_data)
        return self.id_data

    @property
    def design_tree(self) -> DesignTree | None:
        """The tree, none for a material without a design."""
        return self.tree if isinstance(self.tree, DesignTree) else None

    @property
    def reads(self) -> frozenset[bpy.types.ID]:
        """The material with the trees, images and drawn curves its design is made of."""
        return frozenset({self.material}) | (frozenset() if self.design_tree is None else self.design_tree.sources)

    @property
    def required(self) -> Outcome[DesignTree]:
        """The tree, or a fault naming the material that has none."""
        return option.of_optional(self.design_tree).to_result_with(lambda: Fault.of(Reason.ABSENT, self.material, member="material design"))

    # --- [WEARING]

    @classmethod
    def place(
        cls,
        context: bpy.types.Context,
        receiver: bpy.types.Object,
        design: Design | DesignTree,
        /,
        *,
        name: str | None = None,
        like: bpy.types.Material | None = None,
        slots: tuple[int, ...] | None = None,
    ) -> Outcome["MaterialDesign"]:
        """Gives slots of an object, the active one where none are chosen, a new material that holds a design, one `like` another keeping its shading and bake settings.

        A design read from a file or text becomes a tree of its own, and every object given one tree follows it.

        Returns:
            The design of the new material, or a fault with the object as it was.
        """
        with ExitStack() as scope:

            def worn(tree: DesignTree, /) -> Outcome[MaterialDesign]:
                def held(material: bpy.types.Material, made: MaterialDesign, /) -> Outcome[MaterialDesign]:
                    made.tree = tree
                    return assign_material(scope, receiver, material, slots=slots).bind(lambda _: cls.of(material))

                made = bpy_call(tree, bpy.data.materials.new, name or tree.name) if like is None else copy_id(like)
                return build_id(made, lambda material: cls.of(material).bind(partial(held, material)), scope)

            if isinstance(design, DesignTree):
                tree = Ok(design)
            else:
                title = name or ("Material" if design.substance is None else design.substance.name)
                tree = DesignTree.new(title, scene_unit(context), scope).bind(lambda made: made.place(design).map(lambda _: made))
            return commit(tree.bind(worn), scope)

    def vary(self, context: bpy.types.Context, receiver: bpy.types.Object, /) -> Outcome["MaterialDesign"]:
        """Gives an object a material of its own that lays this design, in every slot that wears this one, so that the object alone can change.

        The named fields of the design stand open on the new one, and further stages go behind it. Everything nobody changes
        there follows the design, whoever edits it.

        Returns:
            The design of the new material, or a fault for a material without a design.
        """
        slots = tuple(index for index, slot in enumerate(receiver.material_slots) if slot.material == self.material)

        def over(shared: DesignTree, tree: DesignTree, /) -> Outcome[MaterialDesign]:
            tree.lay(shared)
            return MaterialDesign.place(context, receiver, tree, like=self.material, slots=slots or None)

        with ExitStack() as scope:
            return commit(self.required.bind(lambda shared: DesignTree.new(f"{shared.name} {receiver.name}", scene_unit(context), scope).bind(partial(over, shared))), scope)

    # --- [BAKING]

    def settings(self, unit: float, /) -> BakeSettings:
        """Reads how the object is sampled, `unit` the meters of one scene unit."""
        return BakeSettings(
            uv_map=self.uv_map,
            space=self.space,
            texels=(self.rows or self.columns, self.columns),
            surroundings=self.surroundings * unit if self.use_surroundings else None,
            pitch=self.pitch * unit if self.pitch > 0.0 else None,
            padding=self.margin,
            subdivided=self.use_adaptive_subdivision,
        )

    def lay(self, unit: float, /) -> RasterOptions:
        """Reads where the material lies on the object."""
        x, y, z = (coordinate * unit for coordinate in self.origin)
        turn = self.rotation.to_quaternion()
        return {"origin": (x, y, z), "turn": (turn.x, turn.y, turn.z, turn.w)}

    def surface(self, library: MaterialLibrary, receiver: Receiver, /) -> Callable[[SurfaceDomain], Outcome[PlacedDesign]]:
        """What the design forms on any tile of an object, as it stands when the tile is reached."""
        material = self.material

        def formed(domain: SurfaceDomain, /) -> Outcome[PlacedDesign]:
            over = msgspec.structs.replace(receiver, attributes=domain.attributes)
            return MaterialDesign.of(material).bind(lambda held: held.required.bind(lambda tree: tree.design(library, over)).map(lambda design: PlacedDesign(design, held.lay(receiver.unit))))

        return formed

    def repeating(self, library: MaterialLibrary, unit: float, /) -> Outcome[Design]:
        """Reads the design as it lies on a plane that repeats, where a control that follows a painted attribute keeps its own value."""
        return self.required.bind(lambda tree: tree.design(library, Receiver(frame=numpy.diag((unit, unit, unit, 1.0)), unit=unit)))

    def tile(self, library: MaterialLibrary, unit: float, /, *, texels: int) -> Outcome[Raster]:
        """Lays the design over a plane that repeats."""
        return self.repeating(library, unit).bind(Design.program).bind(lambda program: program.raster(Tile(texels), **self.lay(unit)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def active_item(context: bpy.types.Context, /) -> Outcome[bpy.types.Object]:
    """The active object of a context, or a fault."""
    return option.of_optional(context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, context, member="active object"))


def is_shared(material: bpy.types.Material, item: bpy.types.Object | None, /) -> bool:
    """Whether other objects show a material too, on their own slots or on a mesh they share."""
    return material.users - material.use_fake_user > 1 or (item is not None and item.data is not None and item.data.users > 1)


def scene_unit(context: bpy.types.Context, /) -> float:
    """Meters of one unit of the scene."""
    return length_scale(context.scene.unit_settings) if context.scene is not None else 1.0


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialDesign"]
