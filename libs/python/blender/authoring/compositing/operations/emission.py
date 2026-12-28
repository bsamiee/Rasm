"""Graph and sampled representations of emitted light spectra."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import starmap
from typing import Annotated, Final, get_args

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import chosen, path_key, Step
from rasm.compositing.operations.masks import LUMINANCE, luminance_group
from rasm.compositing.operations.procedural import cased
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import menu_switches
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import decode_controls, item_key
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import NodeInput, Socket
from rasm.nodes.settings.ramps import ColorRamp
from rasm.rasters.color import colorimetry
from rasm.rasters.color.processors import rgb, Stops, WorkingSpace
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.structs import Case
from rasm.render.compositor_effects import COLOR_INPUT

# --- [VALUES] ---------------------------------------------------------------------------

SPECTRUM: Final[Identifier] = "spectrum"

# --- [TYPES] ----------------------------------------------------------------------------

type ColorField = Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor]

type TemperatureField = Annotated[float, NodeInput(node=bpy.types.ShaderNodeBlackbody, input="Temperature")]
type Spectrum = Tint | Incandescence | Gradient


class Tint(Case, frozen=True, kw_only=True):
    """Color graded from start to end by field tone."""

    start: Annotated[ColorField, msgspec.Meta(description="Scene-linear color at tone 0")] = (1.0, 1.0, 1.0, 1.0)
    end: Annotated[ColorField, msgspec.Meta(description="Scene-linear color at tone 1")] = (1.0, 1.0, 1.0, 1.0)


class Incandescence(Case, frozen=True, kw_only=True):
    """Unit-luminance blackbody color graded from cool to hot temperature by field tone."""

    cool: Annotated[TemperatureField, msgspec.Meta(description="Temperature at tone 0")] = 1000.0
    hot: Annotated[TemperatureField, msgspec.Meta(description="Temperature at tone 1")] = 2000.0


class Gradient(Case, frozen=True, kw_only=True):
    """Color read from a color ramp at field tone."""

    ramp: ColorRamp = ColorRamp()


class Emission(msgspec.Struct, frozen=True, kw_only=True):
    """Light a generator adds over its coverage, colored by tone, its luminance at full density in stops."""

    spectrum: Spectrum = Incandescence()
    intensity: Annotated[Stops, msgspec.Meta(description="Luminance at full density in stops")] = 2.0


SPECTRUM_KINDS: Final = get_args(Spectrum.__value__)
COLOR_MENU: Final = Socket(key="color", kind=bpy.types.NodeSocketMenu, description="Spectrum coloring each tone", items=MenuItems.of(Spectrum).items)

# --- [OPERATIONS] -----------------------------------------------------------------------


def spectra(key: Identifier, chosen_spectrum: Spectrum, description: str, toggle: Option[bool] = NOTHING) -> InterfacePanel:
    """Spectrum panel at `key`: color menu defaulting to the chosen case, then tint and blackbody panels, the ramp held by the record."""
    cases = tuple(InterfacePanel.of(item_key(type(case)), case, name=MenuItem.of(type(case)).name) for case in cased(SPECTRUM_KINDS, chosen_spectrum) if not isinstance(case, Gradient))
    color_menu = msgspec.structs.replace(COLOR_MENU, default_value=MenuItem.of(type(chosen_spectrum)).name)
    return InterfacePanel.of(key, Interface(inputs=(color_menu,), panels=cases), description=description, toggle=toggle)


def emission(key: Identifier, light: Emission, description: str, toggle: Option[bool] = NOTHING) -> InterfacePanel:
    """Emission panel at `key`: luminance in stops, then the spectrum panel defaulting to the light's case."""
    interface = msgspec.structs.replace(Interface.from_record(light), panels=(spectra(SPECTRUM, light.spectrum, "Color emitted at each tone"),))
    return InterfacePanel.of(key, interface, description=description, toggle=toggle)


def emitted(shell: GraphInputs, panel: InterfacePanel, light: Emission, tones: tuple[Input[float], *tuple[Input[float], ...]]) -> Outcome[tuple[Expr, ...]]:
    """Returns scene-linear emitted light at each tone through the color menu of an emission panel."""
    return emitter(shell, panel, light).map(lambda evaluate: evaluate(tones))


def emitter(shell: GraphInputs, panel: InterfacePanel, light: Emission) -> Outcome[Callable[[tuple[Input[float], *tuple[Input[float], ...]]], tuple[Expr, ...]]]:
    """Binds native emission controls and working luminance before receiving tone expressions, including tones defined inside a zone."""

    def read(*path: object) -> Expr:
        return shell.input(panel.socket(*path))

    ramp = light.spectrum.ramp if isinstance(light.spectrum, Gradient) else Gradient().ramp
    brightness = math("POWER", 2.0, read(Emission.intensity))

    cool, hot = (read(SPECTRUM, Incandescence, field) for field in (Incandescence.cool, Incandescence.hot))
    start, end = (read(SPECTRUM, Tint, field) for field in (Tint.start, Tint.end))

    def lit(luminance: NodeGroup, tones: tuple[Input[float], *tuple[Input[float], ...]]) -> tuple[Expr, ...]:
        def toned(index: int, tone: Input[float]) -> tuple[Expr, Expr, Expr]:
            body = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", mix(tone, cool, hot)),), socket="Color", socket_type=bpy.types.NodeSocketColor)
            level = luminance.node({COLOR_INPUT.key: body}, LUMINANCE.key)
            gradient = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", tone),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
            named = item_key(panel.key, SPECTRUM, Gradient, Gradient.ramp) if index == 0 else item_key(panel.key, index, Gradient.ramp)
            return mix(tone, start, end), vector_math("DIVIDE", body, level), gradient.keyed(named)

        columns = {MenuItem.of(kind): column for kind, column in zip(SPECTRUM_KINDS, zip(*starmap(toned, enumerate(tones)), strict=True), strict=True)}
        return tuple(vector_math("SCALE", color, brightness) for color in menu_switches(shell.input(panel, SPECTRUM, COLOR_MENU), columns))

    return luminance_group(shell.config).map(lambda group: partial(lit, group))


def colored(values: Mapping[Identifier, Value], current: Spectrum, /, *path: Step) -> Outcome[Spectrum]:
    """Returns the selected spectrum under a panel path, retaining its current ramp."""
    return (
        chosen(values, SPECTRUM_KINDS, *path, COLOR_MENU)
        .map(lambda kind: current if isinstance(current, kind) else kind())
        .bind(lambda case: decode_controls(case, values, item_key(path_key(*path), type(case))))
    )


def spectrum(
    addon: Addon, request: Spectrum, tones: NDArray[numpy.float64], config: PyOpenColorIO.Config, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
) -> Outcome[NDArray[numpy.float64]]:
    """Samples authored RGB tints and ramps or maps unit-luminance blackbodies to the requested working space."""
    match request:
        case Tint(start=start, end=end):
            return Ok((1.0 - tones[:, None]) * numpy.asarray(start[:3]) + tones[:, None] * numpy.asarray(end[:3]))
        case Gradient(ramp=ramp):
            gradient = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", named_attribute("w")),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
            return evaluate_fields(addon.manifest.id, {"w": tones}, gradient).map(lambda values: values[0][:, :3].astype(numpy.float64))
        case Incandescence(cool=cool, hot=hot):
            return rgb(config, working, colorimetry.blackbody((1.0 - tones) * cool + tones * hot))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SPECTRUM", "Emission", "Gradient", "Incandescence", "Spectrum", "Tint", "colored", "emission", "emitted", "emitter", "spectra", "spectrum"]
