"""Light-bearing media over the frame: uniform ray atmosphere with SI transmittance and opacity noise, depth-calibrated Beer-Lambert fog over the Depth pass, and a procedural light field drifting, twirling, and evolving over the clock."""

from typing import Final, override

import bpy
from expression import Ok, Some

from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.effects.camera_inputs import FRAME_METERS
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import path_key
from rasm.compositing.effects.installation import CompositorEffect, depth_precise, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.emission import Emission, emission, emitted, Incandescence
from rasm.compositing.operations.filters import blurred
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, SEED
from rasm.compositing.operations.optics import chief_ray
from rasm.compositing.operations.procedural import bases, Basis, Perlin, textured
from rasm.compositing.operations.shapes import turned
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.terms import Expr, math, mixed, vector, xyz
from rasm.nodes.expressions.textures import MapRange, Noise
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.color.processors import GRAY
from rasm.rasters.sampling.tiles import stream
from rasm.records.faults import Outcome
from rasm.scene_editing.cameras.settings import camera_type

# --- [CONSTANTS] ------------------------------------------------------------------------

# --- [ATMOSPHERE]

HAZE_LEVEL: Final = float(srgb_eotf(217 / 255))
ATTENUATION_LENGTH: Final = Socket(key="attenuation_length", kind=bpy.types.NodeSocketFloat, description="Medium depth in meters passing 1/e of light", min_value=0.0, default_value=30.0)
START: Final = Socket(key="start", kind=bpy.types.NodeSocketFloat, description="Camera distance in meters where medium starts", min_value=0.0)
AMBIENT_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear scattered light", default_value=(HAZE_LEVEL, HAZE_LEVEL, HAZE_LEVEL, 1.0))
TINT: Final = Socket(key="tint", kind=bpy.types.NodeSocketColor, description="Scene-linear spread light factor", default_value=(GRAY, GRAY, GRAY, 1.0))
SPREAD: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Gaussian spread size", min_value=0.0, default_value=0.75)
AMBIENT: Final = InterfacePanel.of("ambient", Interface(inputs=(AMBIENT_COLOR,)), description="Uniformly lit medium scattering one color toward camera")
DIFFUSED: Final = InterfacePanel.of("diffused", Interface(inputs=(TINT, SPREAD)), description="Frame light spread through medium and tinted")
LIGHTS: Final = Interface(panels=(AMBIENT, DIFFUSED))
LIGHT: Final = Socket(key="source", kind=bpy.types.NodeSocketMenu, description="Scattered light source", default_value=AMBIENT.title, items=LIGHTS.menu.items)
INSCATTERING: Final = InterfacePanel.of("inscattering", Interface(inputs=(LIGHT,), panels=LIGHTS.panels), description="Light the medium scatters toward camera")
VARIATION: Final = Socket(key="variation", kind=bpy.types.NodeSocketFloatFactor, description="Largest opacity share field removes", default_value=1.0)
CUTOFF_DISTANCE: Final = Socket(key="distance", kind=bpy.types.NodeSocketFloat, description="Ray distance in meters past which samples keep light", min_value=0.0, default_value=1000.0)
CUTOFF: Final = InterfacePanel.of("cutoff", Interface(inputs=(CUTOFF_DISTANCE,)), description="Ray distance past which samples keep light", toggle=Some(False))

# --- [DEPTH_FOG]

FOG_DENSITY: Final = Socket(key="density", kind=bpy.types.NodeSocketFloat, description="Fog extinction density per meter", min_value=0.0, default_value=0.05)
FOG_START: Final = Socket(key="start", kind=bpy.types.NodeSocketFloat, description="Depth in meters where fog starts", min_value=0.0)
FOG_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear fog light", default_value=(HAZE_LEVEL, HAZE_LEVEL, HAZE_LEVEL, 1.0))

# --- [FIELDS]

FIRE: Final = Perlin(texture=Noise(noise_dimensions="4D", scale=2.5, detail=4.0, distortion=1.0), stretch=2.0, cut=MapRange(from_min=0.17))
GLOW: Final = Emission(spectrum=Incandescence(cool=800.0), intensity=0.0)
DRIFT: Final = Socket(key="drift", kind=bpy.types.NodeSocketVector2D, description="Velocity along field axes in greater frame sides per clock unit", default_value=(0.0, 2.8))
EVOLUTION: Final = Socket(key="evolution", kind=bpy.types.NodeSocketFloat, description="Signed feature evolution per clock unit")
CENTER: Final = Socket(key="center", kind=bpy.types.NodeSocketVector2D, description="Axis pivot in frame fractions", default_value=(0.5, 0.0))
ANGLE: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Turn of field axes")
DENSITY: Final = Socket(key="density", kind=bpy.types.NodeSocketFloat, description="Optical depth at full density", min_value=0.0, default_value=2.0)
SCATTERED: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear light scattered toward camera", default_value=(0.04, 0.04, 0.04, 1.0))
EXTINCTION: Final = InterfacePanel.of("extinction", Interface(inputs=(DENSITY, SCATTERED)), description="Light the field absorbs and scatters", toggle=Some(False))
VORTEX_RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Twirl and widening reach over greater frame side", min_value=0.0, default_value=0.25)
TWIRL: Final = Socket(key="twirl", kind=bpy.types.NodeSocketFloatAngle, description="Turn at center, falling to 0 at radius", default_value=3.0)
ARMS: Final = Socket(key="arms", kind=bpy.types.NodeSocketInt, description="Field repeats around center, 0 leaving rings", min_value=0, default_value=1)
SPIN: Final = Socket(key="spin", kind=bpy.types.NodeSocketFloat, description="Vortex turn in radians per clock unit", default_value=1.0)
TUNNEL: Final = Socket(key="tunnel", kind=bpy.types.NodeSocketFloat, description="Axial sample height per unit radius", min_value=0.0, default_value=1.0)
VORTEX: Final = InterfacePanel.of("vortex", Interface(inputs=(VORTEX_RADIUS, TWIRL, ARMS, SPIN, TUNNEL)), description="Polar twirl of field about center", toggle=Some(False))
WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Horizontal radius over greater frame side", min_value=0.0, default_value=0.5)
HEIGHT: Final = Socket(key="height", kind=bpy.types.NodeSocketFloat, description="Vertical radius over greater frame side", min_value=0.0, default_value=0.5)
ENVELOPE: Final = InterfacePanel.of("envelope", Interface(inputs=(WIDTH, HEIGHT)), description="Falloff before the texture cut", toggle=Some(True))

# --- [MODELS] ---------------------------------------------------------------------------


class Atmosphere(CompositorRecord, frozen=True, kw_only=True):
    """Uniform medium absorbing and scattering light along camera rays, its opacity field basis holding the node settings."""

    noise_basis: Basis = Perlin()

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Mixes inscattered light over the stage input by medium coverage along each camera ray, coverage joining alpha."""
        read, source = shell.input, shell.color
        distance = math("MULTIPLY", shell.layer("Depth"), read(FRAME_METERS)) / chief_ray(source)
        transmittance = math("EXPONENT", math("MINIMUM", read(START) - distance, 0.0) / read(ATTENUATION_LENGTH))
        kept = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", where(read(CUTOFF) * (distance > read(CUTOFF, CUTOFF_DISTANCE)), 1.0, transmittance)),), socket="Image")
        ((field, _),) = textured(
            shell, NOISE.panel(NOISE_BASIS.key), self.noise_basis, shell.space.point, clocked(read, NOISE.panel(CLOCK.key)), read(NOISE, SEED), streams=(stream(Atmosphere.noise_basis),)
        )
        coverage = (1.0 - kept) * (1.0 - switched(read(NOISE), 0.0, field * read(NOISE, VARIATION)))
        alpha = math("MULTIPLY_ADD", source["Alpha"], (1.0 - coverage).keyed("transmitted"), coverage)
        spread = blurred(source, shell.space.pixel_size(read(INSCATTERING, DIFFUSED, SPREAD)))
        lit = shell.menu(INSCATTERING, LIGHT, cases={AMBIENT.item: read(INSCATTERING, AMBIENT, AMBIENT_COLOR), DIFFUSED.item: vector("MULTIPLY", spread, read(INSCATTERING, DIFFUSED, TINT))})
        return Ok(with_alpha(mixed(coverage, source, lit), alpha))

    requested = staticmethod(depth_precise)


class DepthFog(CompositorRecord, frozen=True, kw_only=True):
    """Depth-calibrated height-free Beer-Lambert fog over the Depth pass in scene meters."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Attenuates scene light by exp(-density * max(depth_m - start, 0)) and blends fog light over the frame, coverage joining alpha."""
        read, source = shell.input, shell.color
        depth_m = math("MULTIPLY", shell.layer("Depth"), read(FRAME_METERS))
        transmittance = math("EXPONENT", math("MINIMUM", read(FOG_START) - depth_m, 0.0) * read(FOG_DENSITY)).keyed("transmittance")
        coverage = 1.0 - transmittance
        alpha = math("MULTIPLY_ADD", source["Alpha"], transmittance, coverage)
        return Ok(with_alpha(mixed(coverage, source, read(FOG_COLOR)), alpha))

    requested = staticmethod(depth_precise)


class NoiseField(CompositorRecord, frozen=True, kw_only=True):
    """Procedural light and haze added to frame: fire, smoke, mist, light leaks, and flow, its basis and emission holding their node settings and ramps."""

    basis: Basis = FIRE
    emission: Emission = GLOW

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Emits and extinguishes light over the field's density, coverage as alpha."""
        read, at = shell.input, shell.space
        clock = clocked(read, CLOCK).keyed("clock")
        axis = turned(at, read(CENTER), read(ANGLE))
        radius = read(VORTEX, VORTEX_RADIUS)
        rho = vector("LENGTH", axis) / radius
        phase = math("MULTIPLY_ADD", math("ARCTAN2", axis["Y"], axis["X"]), read(VORTEX, ARMS), math("MULTIPLY_ADD", 1.0 - rho, read(VORTEX, TWIRL), clock * read(VORTEX, SPIN)))
        cone = vector("SCALE", xyz(math("COSINE", phase), math("SINE", phase), read(VORTEX, TUNNEL)), math("MINIMUM", rho, 1.0) * radius)
        reach = math("MAXIMUM", 1.0 - vector("LENGTH", axis / xyz(read(ENVELOPE, WIDTH), read(ENVELOPE, HEIGHT))), 0.0)
        ((density, tone),) = textured(
            shell,
            BASIS,
            self.basis,
            switched(read(VORTEX), axis, cone) - vector("SCALE", read(DRIFT), clock),
            clock * read(EVOLUTION),
            read(SEED),
            loss=switched(read(ENVELOPE), 0.0, 1.0 - reach * reach),
            streams=(stream(NoiseField.basis),),
        )
        coverage = 1.0 - switched(read(EXTINCTION), 1.0, math("EXPONENT", -(density * read(EXTINCTION, DENSITY))))

        def generated(lights: tuple[Expr, ...]) -> Expr:
            light = switched(read(EMISSION), (0.0, 0.0, 0.0), vector("SCALE", lights[0], density)) + vector("SCALE", read(EXTINCTION, SCATTERED), coverage)
            return with_alpha(light, coverage)

        return emitted(shell, EMISSION, self.emission, (tone,)).map(generated)

    requested = staticmethod(precise)


# --- [INTERFACES] -----------------------------------------------------------------------

NOISE_BASIS: Final = bases("basis", Atmosphere().noise_basis, "Procedural opacity field")
NOISE: Final = InterfacePanel.of(
    "noise", Interface(inputs=(VARIATION, SEED), panels=(NOISE_BASIS, InterfacePanel.of(CLOCK.key, Clock(speed=0.0)))), description="Seeded opacity reduction", toggle=Some(False)
)
BASIS: Final = bases("basis", FIRE, "Procedural texture")
EMISSION: Final = emission("emission", GLOW, "Light the field adds", Some(True))

# --- [COMPOSITION] ----------------------------------------------------------------------

atmosphere: Final = CompositorEffect(
    Atmosphere,
    interface=Interface(inputs=(ATTENUATION_LENGTH, START), panels=(INSCATTERING, NOISE, CUTOFF)),
    mix=Mix.RESULT,
    synonyms=("atmosphere", "fog", "haze", "mist", "aerial perspective", "scattering", "medium"),
    main=path_key(ATTENUATION_LENGTH),
    usual=(5.0, 100.0),
    check=Some(lambda _identity, scene, _entry: camera_type("PERSP", "ORTHO").check(bpy.context, Some(scene))),
)
depth_fog: Final = CompositorEffect(
    DepthFog,
    interface=Interface(inputs=(FOG_DENSITY, FOG_START, FOG_COLOR)),
    mix=Mix.RESULT,
    synonyms=("depth fog", "fog", "mist", "haze", "distance fog", "beer-lambert", "z depth", "aerial perspective"),
    main=path_key(FOG_DENSITY),
    usual=(0.005, 0.2),
)
noise_field: Final = CompositorEffect(
    NoiseField,
    interface=Interface(inputs=(DRIFT, EVOLUTION, CENTER, ANGLE, SEED), panels=(BASIS, EMISSION, EXTINCTION, CLOCK, VORTEX, ENVELOPE)),
    mix=Mix.RESULT,
    synonyms=("noise", "noise field", "fire", "smoke", "mist", "clouds", "fog", "light leaks", "flow", "vortex", "procedural"),
    main=path_key(EMISSION.socket(Emission.intensity)),
    usual=(-2.0, 4.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["atmosphere", "depth_fog", "noise_field"]
