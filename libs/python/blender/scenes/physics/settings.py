"""The part an object takes in smoke and fire: the box they are solved in, what gives them, and what stands in their way."""

from enum import auto
from typing import Annotated, Final

import bpy
from mathutils import Color, Vector

from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.enums import DescribedEnum, enum_items
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CHOICES]


class FluidRole(DescribedEnum):
    """Part an object takes in smoke and fire."""

    NONE = auto(), "It takes no part"
    DOMAIN = auto(), "Box they are solved in, as wide as its bounds and along its axes"
    SOURCE = auto(), "It gives smoke, fire, fog, ink or wind"
    BODY = auto(), "It stands in the way, and drags along what lies beside it"


class SourceKind(DescribedEnum):
    """What a source gives."""

    SMOKE = auto(), "Smoke that rises as it is warmer than the air"
    FIRE = auto(), "Flames as high as their height states, with the soot they make"
    COLD_FOG = auto(), "Fog of dry ice, which flows along the floor"
    INK = auto(), "Ink or dye, for a box of water"
    WIND = auto(), "Nothing but its velocity, as a fan does"


class FluidShape(DescribedEnum):
    """How much of its bounds an object fills."""

    MESH = auto(), "The mesh as it is, moving and deforming with it"
    BOX = auto(), "All of its bounds, for a floor, a wall or a burner"
    BALL = auto(), "Its bounds, rounded as far as they go"


class Medium(DescribedEnum):
    """What fills the box at rest."""

    AIR = auto(), "Air at 20 °C"
    WATER = auto(), "Water, for ink and dye"


class SmokeLook(DescribedEnum):
    """What the smoke is made of, which decides how it takes light."""

    SMOKE = auto(), "White smoke of a stage or of oil"
    SOOT = auto(), "Dark smoke of a fire, which glows while it is hot"
    STEAM = auto(), "Drops of water, white and dense"
    DUST = auto(), "Dry soil"
    INK = auto(), "Dye in water, which colors the light that passes"


class FluidFuel(DescribedEnum):
    """What burns, which decides the heat, the soot and the color of the flames."""

    WOOD = auto(), "Wood gas, yellow with soot"
    WAX = auto(), "Wax of candles"
    GAS = auto(), "Methane, blue at its root"
    PROPANE = auto(), "Propane, heavier than air"
    ALCOHOL = auto(), "Ethanol, pale blue and without soot"
    METHANOL = auto(), "Methanol, hardly seen"
    HYDROGEN = auto(), "Hydrogen, lighter than air"
    SODIUM = auto(), "Salt in a flame, orange yellow"
    CALCIUM = auto(), "Calcium, orange"
    STRONTIUM = auto(), "Strontium, red as a flare"
    BARIUM = auto(), "Barium, green"
    COPPER = auto(), "Copper, blue green"

    @property
    def light(self) -> str:
        """Name of the native record that states the light of its burning gas."""
        return {FluidFuel.PROPANE: FluidFuel.GAS, FluidFuel.METHANOL: FluidFuel.ALCOHOL}.get(self, self).name.lower()


class BoxSide(DescribedEnum):
    """Side of the box, along its own axes."""

    LEFT = auto(), "At the start of X"
    RIGHT = auto(), "At the end of X"
    FRONT = auto(), "At the start of Y"
    BACK = auto(), "At the end of Y"
    BELOW = auto(), "At the start of Z"
    ABOVE = auto(), "At the end of Z"


# --- [FORMS]


class FluidPart(bpy.types.PropertyGroup):
    """Whether an object takes part in smoke and fire, and as what."""

    role: Annotated[str, bpy.props.EnumProperty(name="Role", description="Part the object takes in smoke and fire", items=enum_items(FluidRole), default=FluidRole.NONE)]


_SHAPE: Final = bpy.props.EnumProperty(name="Shape", description="How much of its bounds the object fills", items=enum_items(FluidShape), default=FluidShape.MESH)
_GROWTH: Final = bpy.props.FloatProperty(
    name="Thickness", description="Distance the shape reaches past the surface, which gives a plane or another open mesh a body", subtype="DISTANCE", min=0.0, soft_max=0.2, default=0.0
)


class FluidSource(bpy.types.PropertyGroup):
    """What an object gives, each number of it for keyframes and drivers."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Gives", description="What the source gives", items=enum_items(SourceKind), default=SourceKind.SMOKE)]
    amount: Annotated[float, bpy.props.FloatProperty(name="Amount", description="Share of what it usually gives. 0 shuts it", min=0.0, soft_max=4.0, default=1.0)]
    flame_height: Annotated[
        float, bpy.props.FloatProperty(name="Flame Height", description="Mean height of the flames over the source. Tongues reach higher", subtype="DISTANCE", min=0.0, soft_max=5.0, default=0.8)
    ]
    warmth: Annotated[
        float, bpy.props.FloatProperty(name="Warmth", description="Kelvin the smoke is warmer than what fills the box", min=-200.0, max=2000.0, soft_min=0.0, soft_max=300.0, default=40.0)
    ]
    color: Annotated[
        Color,
        bpy.props.FloatVectorProperty(name="Color", description="Color of its smoke or ink. White leaves it as the box shows it", subtype="COLOR", size=3, min=0.0, max=1.0, default=(1.0, 1.0, 1.0)),
    ]
    velocity: Annotated[
        Vector, bpy.props.FloatVectorProperty(name="Velocity", description="Velocity of what leaves, along the object's own axes", subtype="VELOCITY", size=3, soft_min=-20.0, soft_max=20.0)
    ]
    follow: Annotated[float, bpy.props.FloatProperty(name="Follow Motion", description="Share of the object's own motion that what leaves takes along", min=0.0, soft_max=1.0, default=1.0)]
    unsteadiness: Annotated[float, bpy.props.FloatProperty(name="Unsteadiness", description="Swing of the velocity, in eddies as wide as the source", subtype="FACTOR", min=0.0, max=1.0, default=0.1)]
    patches: Annotated[
        float,
        bpy.props.FloatProperty(name="Patches", description="Width of the patches it gives in, which come and go as embers do. 0 gives evenly", subtype="DISTANCE", min=0.0, soft_max=0.5, default=0.0),
    ]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", description="Draw of the patches and eddies", min=0, default=0)]
    shape: Annotated[str, _SHAPE]
    growth: Annotated[float, _GROWTH]


class FluidBody(bpy.types.PropertyGroup):
    """How an object stands in the way."""

    openness: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Openness", description="Share of its speed the flow keeps on the way through, as through a screen or a tree. 0 for a wall", subtype="FACTOR", min=0.0, max=1.0, default=0.0
        ),
    ]
    warmth: Annotated[float, bpy.props.FloatProperty(name="Warmth", description="Kelvin its skin is warmer than what fills the box", min=-200.0, max=2000.0, soft_min=0.0, soft_max=500.0, default=0.0)]
    warming: Annotated[float, bpy.props.FloatProperty(name="Warming", description="How quickly what lies beside it takes that warmth, per second", min=0.0, soft_max=50.0, default=10.0)]
    shape: Annotated[str, _SHAPE]
    growth: Annotated[float, _GROWTH]


class FluidDomain(bpy.types.PropertyGroup):
    """Box smoke and fire are solved in, what fills it, and how the result is seen."""

    cells: Annotated[int, bpy.props.IntProperty(name="Cells", description="Cells of the motion along the longest side", min=8, max=512, soft_max=256, default=64)]
    refinement: Annotated[
        int, bpy.props.IntProperty(name="Refinement", description="Cells of the smoke along one cell of the motion, for finer detail at less cost than more cells", min=1, max=8, default=2)
    ]
    substeps: Annotated[int, bpy.props.IntProperty(name="Substeps", description="Times the objects are read in each frame, for sources that cross many cells in one", min=1, max=16, default=1)]
    lead: Annotated[
        float, bpy.props.FloatProperty(name="Lead", description="Time solved before the first frame, so that smoke stands there already", subtype="TIME_ABSOLUTE", min=0.0, soft_max=10.0, default=0.0)
    ]
    objects: Annotated[
        bpy.types.Collection | None,
        bpy.props.PointerProperty(name="Objects", description="Collection the sources and bodies are taken from. Without one the whole scene takes part", type=bpy.types.Collection),
    ]
    medium: Annotated[str, bpy.props.EnumProperty(name="Filled With", description="What fills the box at rest", items=enum_items(Medium), default=Medium.AIR)]
    closed: Annotated[
        set[str],
        bpy.props.EnumProperty(
            name="Closed Sides",
            description="Sides nothing passes. The others let smoke out and air in",
            items=tuple((side.value, label(side.name.lower()), side.description, "NONE", 1 << index) for index, side in enumerate(BoxSide)),
            options={"ENUM_FLAG"},
            default={BoxSide.BELOW.value},
        ),
    ]
    wind: Annotated[Vector, bpy.props.FloatVectorProperty(name="Wind", description="Velocity of the air outside the open sides", subtype="VELOCITY", size=3, soft_min=-20.0, soft_max=20.0)]
    drag: Annotated[float, bpy.props.FloatProperty(name="Drag", description="How quickly everything in the box settles to the wind, per second", min=0.0, soft_max=2.0, default=0.0)]
    buoyancy: Annotated[
        float, bpy.props.FloatProperty(name="Buoyancy", description="Share of its true weight by which hot matter rises and heavy matter sinks", soft_min=0.0, soft_max=2.0, default=1.0)
    ]
    swirl: Annotated[float, bpy.props.FloatProperty(name="Swirl", description="Spin given back to small eddies the cells blur, per second", min=0.0, soft_max=20.0, default=0.0)]
    fading: Annotated[float, bpy.props.FloatProperty(name="Smoke Fades", description="Share of the smoke that is lost per second. 0 keeps it", min=0.0, soft_max=2.0, default=0.0)]
    cooling: Annotated[
        float, bpy.props.FloatProperty(name="Heat Fades", description="Share of the heat that is lost per second beside what glows away. 0 keeps it", min=0.0, soft_max=2.0, default=0.0)
    ]
    fuel: Annotated[str, bpy.props.EnumProperty(name="Fuel", description="What sources of fire burn", items=enum_items(FluidFuel), default=FluidFuel.WOOD)]
    look: Annotated[str, bpy.props.EnumProperty(name="Smoke Of", description="What the smoke is made of", items=enum_items(SmokeLook), default=SmokeLook.SMOKE)]
    density: Annotated[float, bpy.props.FloatProperty(name="Density", description="Thickness of the smoke against its true one", min=0.0, soft_max=4.0, default=1.0)]
    brightness: Annotated[
        float, bpy.props.FloatProperty(name="Fire Brightness", description="Light of the fire against that of a real one, in the units of Blender's lights", min=0.0, soft_max=4.0, default=1.0)
    ]
    use_velocity: Annotated[bool, bpy.props.BoolProperty(name="Motion Blur", description="Store the velocity as well, which Cycles blurs moving smoke by", default=False)]
    folder: Annotated[str, bpy.props.StringProperty(name="Folder", description="Folder of the solved frames, one for each box", subtype="DIR_PATH")]


# --- [COMPOSITION] ----------------------------------------------------------------------

PART: Final[Attachment[FluidPart]] = Attachment(key="fluid_part", form=FluidPart, owner=bpy.types.Object)
SOURCE: Final[Attachment[FluidSource]] = Attachment(key="fluid_source", form=FluidSource, owner=bpy.types.Object)
BODY: Final[Attachment[FluidBody]] = Attachment(key="fluid_body", form=FluidBody, owner=bpy.types.Object)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BoxSide", "FluidBody", "FluidDomain", "FluidFuel", "FluidPart", "FluidRole", "FluidShape", "FluidSource", "Medium", "SmokeLook", "SourceKind"]
