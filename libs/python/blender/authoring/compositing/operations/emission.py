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

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.transforms import COLOR_INPUT
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import chosen, path_key, Step
from rasm.compositing.operations.masks import LUMINANCE, luminance_group
from rasm.compositing.operations.procedural import cased
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.controls.ramps import Ramp
from rasm.nodes.expressions.choices import menus
from rasm.nodes.expressions.placement import place_group
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, vector
from rasm.nodes.geometry.fields import W
from rasm.nodes.geometry.sampling import sampled
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel, record_interface
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import decoded, item_key
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.color import colorimetry
from rasm.rasters.color.processors import rgb, Stops, WorkingSpace
from rasm.records.faults import Outcome
from rasm.records.fields import Case

# --- [TYPES] ----------------------------------------------------------------------------

type Spectrum = Tint | Incandescence | Gradient

type ColorField = Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor]

type TemperatureField = Annotated[float, StockInput(node=bpy.types.ShaderNodeBlackbody, input="Temperature")]
SPECTRUM: Final[Key] = "spectrum"


# --- [MODELS] ---------------------------------------------------------------------------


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

    ramp: Ramp = Ramp()


class Emission(msgspec.Struct, frozen=True, kw_only=True):
    """Light a generator adds over its coverage, colored by tone, its luminance at full density in stops."""

    spectrum: Spectrum = Incandescence()
    intensity: Annotated[Stops, msgspec.Meta(description="Luminance at full density in stops")] = 2.0


# --- [INTERFACES] -----------------------------------------------------------------------

SPECTRUM_KINDS: Final = get_args(Spectrum.__value__)
COLOR_MENU: Final = Socket(key="color", kind=bpy.types.NodeSocketMenu, description="Spectrum coloring each tone", items=MenuItems.of(Spectrum).items)


# --- [OPERATIONS] -----------------------------------------------------------------------


def spectra(key: Key, chosen_spectrum: Spectrum, description: str, toggle: Option[bool] = NOTHING) -> InterfacePanel:
    """Spectrum panel at `key`: color menu defaulting to the chosen case, then tint and blackbody panels, the ramp held by the record."""
    cases = tuple(InterfacePanel.of(item_key(type(case)), case, name=MenuItem.of(type(case)).name) for case in cased(SPECTRUM_KINDS, chosen_spectrum) if not isinstance(case, Gradient))
    color_menu = msgspec.structs.replace(COLOR_MENU, default_value=MenuItem.of(type(chosen_spectrum)).name)
    return InterfacePanel.of(key, Interface(inputs=(color_menu,), panels=cases), description=description, toggle=toggle)


def emission(key: Key, light: Emission, description: str, toggle: Option[bool] = NOTHING) -> InterfacePanel:
    """Emission panel at `key`: luminance in stops, then the spectrum panel defaulting to the light's case."""
    interface = msgspec.structs.replace(record_interface(light), panels=(spectra(SPECTRUM, light.spectrum, "Color emitted at each tone"),))
    return InterfacePanel.of(key, interface, description=description, toggle=toggle)


def emitted(shell: GraphInputs, panel: InterfacePanel, light: Emission, tones: tuple[Scalar, *tuple[Scalar, ...]]) -> Outcome[tuple[Expr, ...]]:
    """Returns scene-linear emitted light at each tone through the color menu of an emission panel."""
    return emitter(shell, panel, light).map(lambda evaluate: evaluate(tones))


def emitter(shell: GraphInputs, panel: InterfacePanel, light: Emission) -> Outcome[Callable[[tuple[Scalar, *tuple[Scalar, ...]]], tuple[Expr, ...]]]:
    """Binds native emission controls and working luminance before receiving tone expressions, including tones defined inside a zone."""

    def read(*path: object) -> Expr:
        return shell.input(panel.socket(*path))

    ramp = light.spectrum.ramp if isinstance(light.spectrum, Gradient) else Gradient().ramp
    brightness = math("POWER", 2.0, read(Emission.intensity))

    cool, hot = (read(SPECTRUM, Incandescence, field) for field in (Incandescence.cool, Incandescence.hot))
    start, end = (read(SPECTRUM, Tint, field) for field in (Tint.start, Tint.end))

    def lit(luminance: NodeGroup, tones: tuple[Scalar, *tuple[Scalar, ...]]) -> tuple[Expr, ...]:
        def toned(index: int, tone: Scalar) -> tuple[Expr, Expr, Expr]:
            body = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", mixed(tone, cool, hot)),), socket="Color", socket_type=bpy.types.NodeSocketColor)
            level = place_group(luminance, {COLOR_INPUT.key: body}, LUMINANCE.key)
            gradient = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", tone),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
            named = item_key(panel.key, SPECTRUM, Gradient, Gradient.ramp) if index == 0 else item_key(panel.key, index, Gradient.ramp)
            return mixed(tone, start, end), vector("DIVIDE", body, level), gradient.keyed(named)

        columns = {MenuItem.of(kind): column for kind, column in zip(SPECTRUM_KINDS, zip(*starmap(toned, enumerate(tones)), strict=True), strict=True)}
        return tuple(vector("SCALE", color, brightness) for color in menus(shell.input(panel, SPECTRUM, COLOR_MENU), columns))

    return luminance_group(shell.config).map(lambda group: partial(lit, group))


def colored(values: Mapping[Key, Value], current: Spectrum, /, *path: Step) -> Outcome[Spectrum]:
    """Returns the selected spectrum under a panel path, retaining its current ramp."""
    return (
        chosen(values, SPECTRUM_KINDS, *path, COLOR_MENU)
        .map(lambda kind: current if isinstance(current, kind) else kind())
        .bind(lambda case: decoded(case, values, item_key(path_key(*path), type(case))))
    )


def spectrum(
    identity: Identity, request: Spectrum, tones: NDArray[numpy.float64], config: PyOpenColorIO.Config, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
) -> Outcome[NDArray[numpy.float64]]:
    """Samples authored RGB tints and ramps or maps unit-luminance blackbodies to the requested working space."""
    match request:
        case Tint(start=start, end=end):
            return Ok((1.0 - tones[:, None]) * numpy.asarray(start[:3]) + tones[:, None] * numpy.asarray(end[:3]))
        case Gradient(ramp=ramp):
            gradient = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", W),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
            return sampled(identity.manifest.id, {"w": tones}, gradient).map(lambda values: values[0][:, :3].astype(numpy.float64))
        case Incandescence(cool=cool, hot=hot):
            return rgb(config, working, colorimetry.blackbody((1.0 - tones) * cool + tones * hot))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SPECTRUM", "Emission", "Gradient", "Incandescence", "Spectrum", "Tint", "colored", "emission", "emitted", "emitter", "spectra", "spectrum"]
