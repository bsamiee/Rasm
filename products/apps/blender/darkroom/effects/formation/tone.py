"""Tone maps from scene-linear to display-linear: per-channel curves and Hable's response with a scene white read from the frame, Blender 5.4 bundled Khronos PBR Neutral, Photoreceptor, offline Tony McMapface, and runtime-baked Film stocks."""

from collections.abc import Callable, Mapping
from functools import cache, partial
from importlib import resources
import inspect
from itertools import starmap
from math import log2
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Literal, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.nodes.expressions import grouped, placed
from rasm.blender.nodes.graph import composed, Expr, inverted, math, matrix, mixed, RESULT, transformed, vector, where, xyz
from rasm.blender.nodes.interface import Interface, InterfacePanel, item_key, MenuItem, Socket, StockInput
from rasm.blender.render.color.spaces import ColorSpace, EXPOSURE
from rasm.blender.render.compositor.color_ops import AXES, latticed, nonnegative, preserved, spanned, tabled, TILES
from rasm.blender.render.compositor.effects import captured, CompositorEffect, CompositorRecord, EffectScale, entered, GraphInputs, Mix, path_key, Prepared, Stage, value, valued
from rasm.blender.render.compositor.workspace import READ
from rasm.imaging.analysis.metering import Samples
from rasm.imaging.color.authoring import ConfigBuild
from rasm.imaging.color.film import Film
from rasm.imaging.color.luts import cube_split, Lattice, Logarithmic
from rasm.imaging.color.processors import called, color_space, GRAY, processor, REC709_SCENE, rendering_basis, staged
from rasm.imaging.files.buffers import pixels
from rasm.imaging.files.images import ImageFile
from rasm.records import accumulated, Fault, joined, Outcome, Reason

# --- [CONSTANTS] ------------------------------------------------------------------------

SCENE_WHITE: Final[InterfacePanel] = InterfacePanel.of(
    "scene_white",
    Interface(inputs=(Socket(key="stops", kind=bpy.types.NodeSocketFloat, min_value=EXPOSURE.hard_min, max_value=EXPOSURE.hard_max),)),
    description="Manual white in stops from 1.0, read from frame when off",
)
WHITE_STOPS: Final = SCENE_WHITE.inputs[0]
DRAGO_WHITE: Final = float(numpy.log2(100.0))
TONY: Final = "TonyMcMapface Base"
TONY_FOLDER: Final = "tony"
TONY_CONFIG: Final = "config.ocio"
NEUTRAL_VIEW: Final = "Khronos PBR Neutral sRGB"
RESOURCE_KINDS: Final[tuple[Literal["LOCAL", "SYSTEM"], ...]] = ("LOCAL", "SYSTEM")
APPLICATION: Final = InterfacePanel.of(
    "application",
    Interface(
        inputs=(
            Socket(key="preserve_hue", kind=bpy.types.NodeSocketFloatFactor, description="Share of hue twist corrected, channel sum kept", default_value=1.0),
            Socket(key="recover_purity", kind=bpy.types.NodeSocketFloatFactor, description="Share of each inset the return through outset undoes"),
        ),
        panels=tuple(
            InterfacePanel.of(
                channel,
                Interface(
                    inputs=(
                        Socket(key="inset", kind=bpy.types.NodeSocketFloat, description="Share of distance from base gamut edge toward white", min_value=0.0, max_value=0.99),
                        Socket(key="rotation", kind=bpy.types.NodeSocketFloat, description="Share of base gamut rotation limit about white", min_value=-0.999, max_value=0.999),
                    )
                ),
                description=f"{bpy.path.display_name(channel)} rendering primary inset and rotated within base gamut's angular limit",
            )
            for channel in ("red", "green", "blue")
        ),
    ),
    description="Rendering primaries and hue handling around curve",
)
PRESERVE_HUE, RECOVER_PURITY = APPLICATION.inputs
A, B, C, D, E, F = (
    Socket(key=key, kind=bpy.types.NodeSocketFloat, description=description, min_value=low, max_value=high, default_value=default)
    for key, description, low, high, default in (
        ("a", "Shoulder strength", 0.001, 0.5, 0.15),
        ("b", "Linear strength", 0.0, 0.6, 0.5),
        ("c", "Linear angle", 0.0, 0.3, 0.1),
        ("d", "Toe strength", 1e-6, 0.9, 0.2),
        ("e", "Toe numerator", 0.0001, 0.05, 0.02),
        ("f", "Toe denominator", 0.2, 0.6, 0.3),
    )
)
ADAPTATION: Final = tuple(
    Socket(key=item_key(*name.lower().split()), kind=StockInput(node=bpy.types.CompositorNodeTonemap, input=name)) for name in ("Intensity", "Contrast", "Light Adaptation", "Chromatic Adaptation")
)
BASE_FILM: Final = Film()
FILM_STOCKS: Final[tuple[tuple[Key, MenuItem, Film], ...]] = (
    ("film", MenuItem(name="Film", description="Negative and print film at flim's default stocks"), BASE_FILM),
    (
        "nostalgia",
        MenuItem(name="Film Nostalgia", description="Warm faded film at flim's nostalgia stocks"),
        msgspec.structs.replace(
            BASE_FILM,
            pre_exposure=5.563035,
            gains=(1.1, BASE_FILM.gains[1], 1.2),
            span=23.0 - BASE_FILM.low,
            negative=msgspec.structs.replace(BASE_FILM.negative, exposure=5.8),
            backlight=(0.99, 1.1, 1.035989),
            positive=msgspec.structs.replace(BASE_FILM.positive, density=40.0),
            black_point=-0.005,
            saturation=1.1,
        ),
    ),
    (
        "silver",
        MenuItem(name="Film Silver", description="Cool dense film at flim's silver stocks"),
        msgspec.structs.replace(
            BASE_FILM,
            pre_exposure=3.9,
            pre_filter=(0.95, 0.975, 1.0),
            gains=(BASE_FILM.gains[0], BASE_FILM.gains[1], 1.06),
            negative=msgspec.structs.replace(BASE_FILM.negative, exposure=4.7, density=7.0),
            backlight=(0.9992, 0.99, 1.0),
            positive=msgspec.structs.replace(BASE_FILM.positive, exposure=4.7, density=30.0),
            black_point=0.0005,
            post_filter=(1.0, 1.0, 0.96),
            saturation=1.0,
        ),
    ),
)
STOCK: Final = Socket(key="stock", kind=bpy.types.NodeSocketMenu, description="Negative and print film stock", default_value=FILM_STOCKS[0][1].name, items=tuple(item for _, item, _ in FILM_STOCKS))

# --- [MODELS] ---------------------------------------------------------------------------


class ToneCurve(CompositorRecord, frozen=True, kw_only=True):
    """Scene-linear to display-linear curve applied per rendering channel, its rendering primaries moving from a base colorspace."""

    space: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Applies the live per-channel curve between rendering primaries inset and rotated within the base gamut."""

        def body(basis: NDArray[numpy.float64]) -> Outcome[Expr]:
            normalized = basis / basis[1].sum()
            white_xyz = normalized.sum(axis=1)
            white = white_xyz[:2] / white_xyz.sum()
            offsets = (basis / basis.sum(axis=0))[:2].T - white
            edges = numpy.roll(offsets, -1, axis=0) - offsets
            normals, spans = edges[:, ::-1] * (1.0, -1.0), offsets[:, 0] * edges[:, 1] - offsets[:, 1] * edges[:, 0]
            angles = numpy.sort(numpy.arctan2(offsets[:, 1], offsets[:, 0]))
            limit = float((numpy.pi - numpy.diff(numpy.append(angles, angles[0] + 2.0 * numpy.pi)).max()) / 2.0)
            planar = (*map(float, white), 0.0)

            def primary(offset: NDArray[numpy.float64], panel: InterfacePanel) -> tuple[Expr, Expr]:
                inset, rotation = panel.inputs
                turned = Expr(
                    kind=bpy.types.ShaderNodeVectorRotate,
                    inputs=(("Vector", (*map(float, offset), 0.0)), ("Angle", shell.input(rotation) * limit)),
                    members={"rotation_type": "Z_AXIS"},
                    socket="Vector",
                    socket_type=bpy.types.NodeSocketVector,
                )
                first, second, third = (vector("DOT_PRODUCT", turned, (*map(float, normal), 0.0)) / float(span) for normal, span in zip(normals, spans))
                edge = vector("MULTIPLY_ADD", turned, 1.0 / math("MAXIMUM", math("MAXIMUM", first, second), third), planar)
                share = shell.input(inset)
                return mixed(1.0 - share, planar, edge), mixed(1.0 - shell.input(RECOVER_PURITY) * share, planar, edge)

            insets, outsets = zip(*map(primary, offsets, APPLICATION.panels))
            triple = tuple(map(float, white_xyz))
            to_xyz = matrix({(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(normalized)})
            from_xyz = matrix({(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(numpy.linalg.inv(normalized))})
            rendering = transformed(nonnegative(shell.color), composed(from_xyz, spanned(insets, triple)), kind=bpy.types.FunctionNodeTransformDirection)
            shaped = shell.menu(
                CURVE,
                cases={
                    panel.item: xyz(
                        *(
                            placed(group.group, {level.key: rendering[axis]} | {socket.key: shell.input(panel, socket) for socket in parameters}, RESULT)
                            for axis in AXES
                            for level, *parameters in (group.group.interface.inputs,)
                        )
                    )
                    for group, panel in CASES
                },
            )
            return Ok(transformed(preserved(rendering, shaped, shell.input(PRESERVE_HUE)), composed(inverted(spanned(outsets, triple)), to_xyz), kind=bpy.types.FunctionNodeTransformDirection))

        return rendering_basis(shell.config, self.space).bind(body)

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            """Reads the selected curve's scene white from the entering image while its manual white is off."""
            return white_panel(stage.values).bind(lambda found: found.map(lambda panel: read_white(stage, (panel,), Ok)).default_value(Ok(NOTHING)))

        return prepared


class Hable(CompositorRecord, frozen=True, kw_only=True):
    """White-normalized Uncharted 2 response with independent authored coefficients, a metered white refused at zero contrast."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Applies independent Hable coefficients normalized at the live white, the response held in log magnitude and sign past middle tones."""
        a, b, c, d, e, f = map(shell.input, (A, B, C, D, E, F))
        stops = shell.input(WHITE_STOPS)
        white = 2.0**stops
        slope_raw, intercept_raw = a * (f - e), b * (c * f - e)
        normalizer = math("MULTIPLY_ADD", white, slope_raw, intercept_raw)
        slope, intercept = slope_raw / normalizer, intercept_raw / normalizer

        def binary(operand: Expr) -> Expr:
            return math("LOGARITHM", operand, 2.0)

        slope_log, slope_sign, intercept_log, intercept_sign = binary(abs(slope)), math("SIGN", slope), binary(abs(intercept)), math("SIGN", intercept)
        denominator = math("MULTIPLY_ADD", white, math("MULTIPLY_ADD", a, white, b), d * f)

        def response(level: Expr) -> Expr:
            delta, logarithm = level - white, binary(level)
            sloped = logarithm + slope_log
            crossed = intercept_log > sloped
            larger, smaller = where(crossed, intercept_log, sloped), where(crossed, sloped, intercept_log)
            summed = math("MULTIPLY_ADD", slope_sign * intercept_sign, 2.0 ** (smaller - larger), 1.0)
            present = abs(intercept_sign)
            factor = math("MULTIPLY_ADD", delta, slope, 1.0)
            centered = level > white * 0.5
            factor_log = where(centered, binary(abs(factor)), where(present, larger + binary(summed), sloped))
            factor_sign = where(centered, math("SIGN", factor), where(present, where(crossed, intercept_sign, slope_sign), slope_sign))
            magnitude = where(centered, abs(factor), where(present, summed, 1.0))
            scale = math("MAXIMUM", level, d)
            scaled = math("MULTIPLY_ADD", level / scale, math("MULTIPLY_ADD", a, level, b), d / scale * f)
            low_log = logarithm - stops + factor_log + (binary(denominator) - (binary(scale) + binary(scaled)))
            low = where((level > 0.0) * (magnitude > 0.0), 2.0**low_log * factor_sign, 0.0)
            inverse = 1.0 / level
            weight = where(centered, math("MULTIPLY_ADD", delta / level, slope, inverse), math("MULTIPLY_ADD", intercept, inverse, slope))
            high = weight * denominator / (white * math("MULTIPLY_ADD", d * f, inverse * inverse, math("MULTIPLY_ADD", b, inverse, a)))
            return where(level > 1.0, high, low)

        lifted = nonnegative(shell.color)
        return Ok(xyz(*(response(lifted[axis]) for axis in AXES)))

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            """Reads the Hable scene white from the entering image while its manual white is off, refusing a white holding no contrast."""
            return read_white(stage, (), partial(contrasted, stage.values))

        return prepared


class Neutral(CompositorRecord, frozen=True, kw_only=True):
    """Blender 5.4 bundled Khronos PBR Neutral LUT applied in Linear Rec.709 before converting back for any display gamut."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Applies Blender 5.4's bundled `luts/pbrNeutral.cube` over its OCIO allocation in Linear Rec.709."""

        def applied(held: tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]) -> Outcome[Expr]:
            allocation, lattice, plane = held
            return tabled(item_key(Neutral), "Khronos PBR Neutral", lattice, plane, allocated(shell.color, allocation), shell.config)

        return bundled_colormanagement().bind(neutral_lut).bind(applied)

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE


class Photoreceptor(CompositorRecord, frozen=True, kw_only=True):
    """Reinhard and Devlin's response against frame adaptation level."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Runs the R/D Photoreceptor Tonemap node, a zero contrast read from the frame's luminance range."""
        return Ok(
            Expr(
                kind=bpy.types.CompositorNodeTonemap,
                inputs=(("Image", shell.color), ("Type", "R/D Photoreceptor"), *((stock.input, shell.input(socket)) for socket in ADAPTATION for stock in socket.stock.to_list())),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            )
        )


class Tony(CompositorRecord, frozen=True, kw_only=True):
    """Tony McMapface's bundled offline OCIO colorspace in linear Rec.709."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Samples the bundled Tony McMapface OCIO colorspace merged into the scene config and decoded to display-linear."""

        def stage[T: PyOpenColorIO.Transform](kind: type[T], transform: PyOpenColorIO.Transform) -> Outcome[T]:
            return staged(kind, transform).to_result_with(partial(Fault.of, Reason.ABSENT, TONY, member=kind))

        def tabled_tony(config: PyOpenColorIO.Config, rec709: str, allocation: PyOpenColorIO.AllocationTransform, conversion: PyOpenColorIO.ColorSpaceTransform) -> Outcome[Expr]:
            low, high = allocation.getVars()
            transform = PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=rec709, dst=TONY), PyOpenColorIO.ColorSpaceTransform(src=conversion.getDst(), dst=rec709)])
            return (
                processor(config, transform)
                .bind(lambda built: stage(PyOpenColorIO.Lut3DTransform, built.createGroupTransform()))
                .bind(lambda table: latticed(item_key(Tony), "Tony McMapface", config, transform, Lattice(size=table.getGridSize(), shaper=Logarithmic(low=low, span=high - low)), shell.color))
            )

        def sampled(folder: Path, config: PyOpenColorIO.Config) -> Outcome[Expr]:
            config.addSearchPath(str(folder))
            stated = config.getColorSpace(TONY).getTransform(PyOpenColorIO.COLORSPACE_DIR_FROM_REFERENCE)
            return joined(
                partial(tabled_tony, config),
                color_space(config, REC709_SCENE).map(PyOpenColorIO.ColorSpace.getName),
                stage(PyOpenColorIO.AllocationTransform, stated),
                stage(PyOpenColorIO.ColorSpaceTransform, stated),
            )

        with resources.as_file(resources.files(__package__ or "darkroom.effects.formation").joinpath(TONY_FOLDER)) as located:
            folder = located.resolve()
            return (
                Ok(folder / TONY_CONFIG)
                .filter_with(Path.is_file, lambda _: Fault.of(Reason.ABSENT, folder, member="Tony McMapface config"))
                .bind(lambda path: ConfigBuild(sources=(path,)).absorbed(shell.config))
                .bind(partial(sampled, folder))
            )

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE


class FilmTone(CompositorRecord, frozen=True, kw_only=True):
    """Negative and print film formation baked at runtime into tetrahedral compositor LUTs over Film, Film Nostalgia, and Film Silver stocks."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Switches across the cached runtime-baked film stock LUTs in Linear Rec.709 without an OCIO config install."""

        def stock_case(stock_key: Key, item: MenuItem, stock: Film) -> Outcome[tuple[MenuItem, Expr]]:
            return baked_film(stock).bind(lambda plane: tabled(item_key("film", stock_key), item.name, stock.lattice, plane, shell.color, shell.config)).map(lambda expr: (item, expr))

        return accumulated(starmap(stock_case, FILM_STOCKS)).map(lambda pairs: shell.menu(STOCK, cases=dict(pairs)))

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CURVES]


@grouped(kind=bpy.types.CompositorNodeTree)
def sigmoid(
    level: Expr,
    contrast: Annotated[Expr | float, msgspec.Meta(ge=0.1, le=10.0, description="Slope at middle gray, setting compressed scene range")] = 1.5,
    skew: Annotated[Expr | float, msgspec.Meta(ge=-1.0, le=1.0, description="Contrast moved into shadows below 0 and highlights above 0")] = 0.0,
    display_white: Annotated[Expr | float, msgspec.Meta(ge=0.2, le=16.0, description="Display value approached at infinity, 1 at reference white")] = 1.0,
    display_black: Annotated[Expr | float, msgspec.Meta(ge=0.0, le=0.15, description="Display value at scene zero")] = 0.000152,
) -> Expr:
    """Log-logistic response pinning scene zero to black and middle gray to itself."""
    skewed = math("POWER", 0.2, skew)
    inverse = 1.0 / skewed
    gray = math("POWER", GRAY / display_white, inverse)
    relation = (1.0 - gray) / gray
    slope = contrast * (1.0 - GRAY) / (skewed * (1.0 - gray))
    floor = math("POWER", display_black / display_white, inverse)
    root = (relation * floor / (1.0 - floor)) ** (1.0 / slope)
    fog = root * GRAY / (1.0 - root)
    relative = (fog + math("MAXIMUM", level, 0.0)) / (fog + GRAY)
    rising = relative**slope
    ratio = where(relative > 1.0, 1.0 / math("MULTIPLY_ADD", relation, relative ** (slope * -1.0), 1.0), rising / (relation + rising))
    return ratio**skewed * display_white


@grouped(kind=bpy.types.CompositorNodeTree)
def piecewise_power(
    level: Expr,
    toe_strength: Annotated[Expr | float, msgspec.Meta(ge=0.0, le=1.0, description="Toe depth below linear segment")] = 0.5,
    toe_length: Annotated[Expr | float, msgspec.Meta(ge=0.0, le=1.0, description="Lower range the toe spans, applied as its 2.2 power")] = 0.5,
    shoulder_strength: Annotated[Expr | float, msgspec.Meta(ge=0.0, le=16.0, description="Stops of highlight range the shoulder holds above white")] = 2.0,
    shoulder_length: Annotated[Expr | float, msgspec.Meta(ge=1e-5, le=1.0, description="Upper range the shoulder spans")] = 0.5,
    shoulder_angle: Annotated[Expr | float, msgspec.Meta(ge=0.0, le=1.0, description="Shoulder overshoot past white")] = 1.0,
    gamma: Annotated[Expr | float, msgspec.Meta(ge=0.1, le=10.0, description="Linear segment power")] = 1.0,
) -> Expr:
    """Hable's toe, linear, and shoulder segments normalized at their white point."""
    toe_end = math("POWER", toe_length, 2.2) * 0.5
    toe_height = (1.0 - toe_strength) * toe_end
    span = (1.0 - shoulder_length) * (1.0 - toe_height)
    white = toe_end + (1.0 - toe_height) + (math("POWER", 2.0, shoulder_strength) - 1.0)
    overshoot = shoulder_angle * shoulder_strength
    normalized, toe_x, shoulder_x = level / white, toe_end / white, (toe_end + span) / white
    line = math("MULTIPLY_ADD", white, normalized, toe_height - toe_end) ** gamma
    toe_level, shoulder_level = (math("MAXIMUM", height**gamma, 1e-5) for height in (toe_height, toe_height + span))
    toe_slope, shoulder_slope = (gamma * white * level ** (1.0 - 1.0 / gamma) for level in (toe_level, shoulder_level))
    ceiling = math("POWER", overshoot * 0.5 + 1.0, gamma)
    toe = (normalized / toe_x) ** (toe_slope * toe_x / toe_level) * toe_level
    origin = overshoot * 2.0 + 1.0
    run, rise = origin - shoulder_x, ceiling - shoulder_level
    exponent = shoulder_slope * run / rise

    def shoulder(position: Expr | float) -> Expr:
        return ceiling - ((origin - position) / run) ** exponent * rise

    shaped = where(normalized > 0.0, where(normalized < toe_x, toe, where(normalized < shoulder_x, line, where(normalized < origin, shoulder(normalized), ceiling))), 0.0)
    return shaped / shoulder(1.0)


@grouped(kind=bpy.types.CompositorNodeTree)
def logarithmic(
    level: Expr,
    bias: Annotated[Expr | float, msgspec.Meta(ge=0.5, le=1.0, description="Logarithm base shape between 2 at black and 10 at scene white")] = 0.85,
    display_white: Annotated[Expr | float, msgspec.Meta(ge=0.2, le=16.0, description="Display value at scene white, 1 at reference white")] = 1.0,
    scene_white_stops: Expr | float = DRAGO_WHITE,
) -> Expr:
    """Drago's adaptive logarithm mapping scene white to display white."""
    white, clipped = math("POWER", 2.0, scene_white_stops), math("MAXIMUM", level, 0.0)

    def natural(operand: Expr | float) -> Expr:
        lifted = operand + 1.0
        delta = lifted - 1.0
        return where(delta > 0.0, math("LOGARITHM", lifted, numpy.e) * (operand / delta), operand)

    base = math("MULTIPLY_ADD", (clipped / white) ** math("LOGARITHM", bias, 0.5), 8.0, 2.0)
    return natural(clipped) / (natural(white) / float(numpy.log(10.0)) * math("LOGARITHM", base, numpy.e)) * display_white


@grouped(kind=bpy.types.CompositorNodeTree)
def reinhard_extended(level: Expr, scene_white_stops: Expr | float = 0.0) -> Expr:
    """Reinhard's photographic response with a finite scene white mapping to one."""
    return level / (level + 1.0) * (level / math("POWER", 2.0, scene_white_stops * 2.0) + 1.0)


# --- [LUTS]


def bundled_colormanagement() -> Outcome[Path]:
    """Locates Blender's bundled `datafiles/colormanagement` directory holding `config.ocio` and `luts/pbrNeutral.cube`."""
    return option.of_optional(
        next(
            (
                candidate
                for kind in RESOURCE_KINDS
                if (candidate := Path(bpy.utils.resource_path(kind)) / "datafiles" / "colormanagement").is_dir()
                and (candidate / "config.ocio").is_file()
                and (candidate / "luts" / "pbrNeutral.cube").is_file()
            ),
            None,
        )
    ).to_result_with(partial(Fault.of, Reason.ABSENT, "Blender colormanagement", member="luts/pbrNeutral.cube"))


@cache
def neutral_lut(folder: Path) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
    """Reads Blender's bundled `Khronos PBR Neutral sRGB` allocation and `luts/pbrNeutral.cube` table."""

    def extracted(config: PyOpenColorIO.Config) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
        def stage[T: PyOpenColorIO.Transform](kind: type[T], transform: PyOpenColorIO.Transform) -> Outcome[T]:
            return staged(kind, transform).to_result_with(partial(Fault.of, Reason.ABSENT, NEUTRAL_VIEW, member=kind))

        def split_lut(allocation: PyOpenColorIO.AllocationTransform, file_tx: PyOpenColorIO.FileTransform) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
            return (
                cube_split(config, file_tx)
                .bind(lambda parts: parts[1].to_result_with(partial(Fault.of, Reason.ABSENT, file_tx.getSrc(), member="3D LUT")))
                .map(lambda held: (tuple(map(float, allocation.getVars())), held[0], held[1]))
            )

        return (
            option
            .of_optional(config.getViewTransform(NEUTRAL_VIEW))
            .to_result_with(partial(Fault.of, Reason.ABSENT, folder / "config.ocio", member=NEUTRAL_VIEW))
            .map(lambda view: view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE))
            .bind(lambda stated: joined(split_lut, stage(PyOpenColorIO.AllocationTransform, stated), stage(PyOpenColorIO.FileTransform, stated)))
        )

    return called(PyOpenColorIO.Config.CreateFromFile, folder / "config.ocio", str(folder / "config.ocio")).bind(extracted)


def allocated(color: Expr, variables: tuple[float, ...]) -> Expr:
    """Encodes straight RGB through an OCIO base-2 logarithmic allocation transform."""
    match variables:
        case (low, high):
            return xyz(*(math("MULTIPLY_ADD", math("LOGARITHM", math("MAXIMUM", color[axis], 2.0**low), 2.0), 1.0 / (high - low), -low / (high - low)) for axis in AXES))
        case (low, high, offset):
            tiny = float(numpy.finfo(numpy.float32).tiny)
            return xyz(*(math("MULTIPLY_ADD", math("LOGARITHM", math("MAXIMUM", color[axis] + offset, tiny), 2.0), 1.0 / (high - low), -low / (high - low)) for axis in AXES))
        case _:
            return color


@cache
def baked_film(stock: Film) -> Outcome[NDArray[numpy.float32]]:
    """Bakes one `Film` stock over its logarithmic lattice into a packed float32 compositor LUT plane."""
    return stock.lattice.samples().bind(stock.developed)


# --- [PANELS]


def white_panel_default(stops: Value, /, *, toggle: bool) -> InterfacePanel:
    """Scene white panel at a default white in stops, its toggle starting on or off."""
    return msgspec.structs.replace(SCENE_WHITE, toggle=Some(toggle)).defaulted({WHITE_STOPS.key: stops})


# --- [WHITE]


def measured(config: PyOpenColorIO.Config, plane: NDArray[numpy.float32]) -> Outcome[float]:
    """Returns the scene white in stops from 1.0 read from covered scene-linear pixels, refusing a frame with no finite white."""
    refused = partial(Fault.of, Reason.OUTSIDE, "White metering", member="covered pixels holding finite luminance")
    return (
        Samples
        .of(config, plane)
        .bind(lambda samples: samples.extent().to_result_with(partial(refused, str(plane.shape))))
        .filter_with(lambda extent: extent.white > 0.0, lambda extent: refused(extent.white))
        .map(lambda extent: log2(extent.white))
    )


def contrast_normalization(white: float, a: float, b: float, c: float, e: float, f: float, /) -> float:
    """Hable normalization at a linear white under shoulder strength `a`, linear strength `b`, linear angle `c`, toe numerator `e`, and toe denominator `f`."""
    return white * a * (f - e) + b * (c * f - e)


def contrasted(values: Mapping[Key, Value], stops: float) -> Outcome[float]:
    """Keeps a Hable white in stops whose normalization holds nonzero contrast under the coefficients the values hold."""
    return (
        accumulated(value(values, float, socket) for socket in (A, B, C, E, F))
        .filter_with(lambda held: contrast_normalization(2.0**stops, *held) != 0.0, lambda _: Fault.of(Reason.OUTSIDE, path_key(SCENE_WHITE), stops, member="scene white holding nonzero contrast"))
        .map(lambda _: stops)
    )


def white_panel(values: Mapping[Key, Value]) -> Outcome[Option[InterfacePanel]]:
    """Case panel of the selected curve when it reads a scene white."""
    return value(values, str, CURVE).map(lambda name: option.of_optional(WHITENED.get(name)))


def read_white(stage: Stage, prefix: tuple[InterfacePanel, ...], kept: Callable[[float], Outcome[float]]) -> Outcome[Option[Prepared]]:
    """Reads the scene white under a panel prefix from the entering image while its manual white is off, keeping the stops `kept` accepts."""
    return value(stage.values, bool, *prefix, SCENE_WHITE).bind(
        lambda manual: Ok(NOTHING) if manual else pixels(stage.image).bind(partial(measured, stage.config)).bind(kept).map(lambda stops: Some({path_key(*prefix, WHITE_STOPS): stops}))
    )


def meter_white(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure the curve's scene white from stage input."""
    config = PyOpenColorIO.GetCurrentConfig()

    def manual(prefix: tuple[InterfacePanel, ...], stops: float) -> Outcome[bool]:
        return entered(identity, entry, {path_key(*prefix, SCENE_WHITE): True, path_key(*prefix, WHITE_STOPS): stops})

    def curved(values: Mapping[Key, Value]) -> Outcome[bool]:
        return (
            white_panel(values)
            .bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, entry.name, member="curve reading a scene white")))
            .bind(lambda panel: measured(config, file.pixels).bind(partial(manual, (panel,))))
        )

    def hable_white(values: Mapping[Key, Value]) -> Outcome[bool]:
        return measured(config, file.pixels).bind(partial(contrasted, values)).bind(partial(manual, ()))

    return captured(identity, entry).map(valued).bind(hable_white if entry in hable.entries(identity, scene) else curved)


# --- [COMPOSITION] ----------------------------------------------------------------------

CASES: Final = tuple(
    (
        group,
        InterfacePanel.of(
            group.body.__name__,
            Interface(
                inputs=tuple(socket for socket in parameters if socket.key != WHITE_STOPS.key),
                panels=tuple(white_panel_default(socket.default_value, toggle=False) for socket in parameters if socket.key == WHITE_STOPS.key),
            ),
            description=inspect.getdoc(group.body),
        ),
    )
    for group in (sigmoid, piecewise_power, logarithmic, reinhard_extended)
    for _, *parameters in (group.group.interface.inputs,)
)
WHITENED: Final = MappingProxyType({panel.item.name: panel for _, panel in CASES if panel.panels})
CURVE: Final = Socket(key="curve", kind=bpy.types.NodeSocketMenu, description="Curve each rendering channel takes", default_value=CASES[0][1].item.name, items=tuple(panel.item for _, panel in CASES))
METER: Final = READ.measuring(meter_white)
HABLE_WHITE: Final = white_panel_default(float(numpy.log2(11.2)), toggle=True)

tone_curve: Final = CompositorEffect(
    record=ToneCurve,
    interface=Interface(inputs=(CURVE,), panels=(*(panel for _, panel in CASES), APPLICATION)),
    mix=Mix.STRAIGHT,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("tone curve", "tonemap", "filmic", "sigmoid", "drago", "reinhard", "piecewise", "rolloff", "highlights"),
    main=CASES[0][1].socket("contrast").key,
    usual=(0.5, 3.0),
    registers=(METER,),
)
hable: Final = CompositorEffect(
    record=Hable,
    interface=Interface(inputs=(A, B, C, D, E, F), panels=(HABLE_WHITE,)),
    mix=Mix.STRAIGHT,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("hable", "tonemap", "uncharted", "filmic", "shoulder", "toe"),
    main=HABLE_WHITE.inputs[0].key,
    usual=(1.0, 6.0),
    registers=(METER,),
)
neutral: Final = CompositorEffect(
    record=Neutral, mix=Mix.STRAIGHT, pointwise=True, scale=EffectScale.BROAD, synonyms=("neutral", "khronos", "pbr neutral", "tonemap", "gltf", "commerce"), main=None, usual=None, registers=(TILES,)
)
photoreceptor: Final = CompositorEffect(
    record=Photoreceptor,
    interface=Interface(inputs=ADAPTATION),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("photoreceptor", "reinhard", "devlin", "tonemap", "adaptation", "hdr"),
    main=ADAPTATION[0].key,
    usual=(-2.0, 2.0),
)
tony: Final = CompositorEffect(
    record=Tony, mix=Mix.STRAIGHT, pointwise=True, scale=EffectScale.BROAD, synonyms=("tony", "mcmapface", "tonemap", "sdr", "lut", "filmic"), main=None, usual=None, registers=(TILES,)
)
film: Final = CompositorEffect(
    record=FilmTone,
    interface=Interface(inputs=(STOCK,)),
    mix=Mix.STRAIGHT,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("film", "flim", "print", "negative", "nostalgia", "silver", "analog", "stock", "tonemap"),
    main=None,
    usual=None,
    registers=(TILES,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FILM_STOCKS", "STOCK", "FilmTone", "Hable", "Neutral", "Photoreceptor", "ToneCurve", "Tony", "film", "hable", "neutral", "photoreceptor", "tone_curve", "tony"]
