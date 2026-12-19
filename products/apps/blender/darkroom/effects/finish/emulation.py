"""Video path emulation: JPEG coding, digital corruption, tape playback, and analog reception in BT.601 luma and color difference, shown on a picture tube with vertical roll, power-off collapse, screen-glass glow, beam scanlines, phosphor masks, and glass curvature."""

from collections.abc import Callable
from functools import partial
from itertools import product
from types import MappingProxyType
from typing import Annotated, Final, override

import bpy
from expression import Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.blender.nodes.expressions import EXPRESSIONS
from rasm.blender.nodes.interface import decoded, Interface, InterfacePanel, Socket
from rasm.blender.nodes.items import MenuItem
from rasm.blender.nodes.terms import Component, Expr, math, mixed, rgba, Scalar, switched, vector, where, xyz
from rasm.blender.nodes.textures import WhiteNoise
from rasm.blender.render.compositor.color_ops import from_ycc, ycc
from rasm.blender.render.compositor.coordinates import Border, dimensions, extended, uv_mapped
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix, precise, Prepared, Stage
from rasm.blender.render.compositor.filters import blurred
from rasm.blender.render.compositor.inputs import FRAME_SCALE, GraphInputs, path_key, toggled, value
from rasm.blender.render.compositor.motion import CLOCK, Clock, clocked, origin, SEED, timing
from rasm.blender.render.outputs.framing import capacity
from rasm.imaging.color.colorimetry import ycbcr_weights
from rasm.imaging.files.buffers import associated, Depth, located, pixels, rescaled, resized, unassociated
from rasm.imaging.files.formats import generations, Subsampling
from rasm.imaging.geometry.arithmetic import Elementwise, gaussian, Namespace
from rasm.imaging.sampling.tiles import stream
from rasm.records.faults import accumulated, combined, joined, Outcome
from rasm.records.fields import Count

# --- [CONSTANTS] ------------------------------------------------------------------------

LINES: Final = Socket(key="lines", kind=bpy.types.NodeSocketInt, description="Raster lines across frame height", min_value=1, default_value=480)
COVERAGE: Final = Socket(key="coverage", kind=bpy.types.NodeSocketFloatFactor, description="Share of corrupted cells per pattern", default_value=0.2)
CELL_WIDTH: Final = Socket(key="cell_width", kind=bpy.types.NodeSocketFloat, description="Corrupted cell width over greater frame side", min_value=1e-6, default_value=0.03)
CELL_HEIGHT: Final = Socket(key="cell_height", kind=bpy.types.NodeSocketFloat, description="Corrupted cell height over greater frame side", min_value=1e-6, default_value=0.03)
DISPLACEMENT: Final = Socket(key="displacement", kind=bpy.types.NodeSocketFloat, description="Greatest horizontal cell shift as a frame share", min_value=0.0, default_value=0.004)
SPLIT: Final = Socket(key="split", kind=bpy.types.NodeSocketFloat, description="Opposing red and blue offsets across frame as a frame share", min_value=0.0)
POWER: Final = Socket(key="chroma", kind=bpy.types.NodeSocketFloatFactor, description="Sign-preserving chroma power in struck cells", default_value=0.6)
CORRUPTION: Final = InterfacePanel.of(
    "corruption", Interface(inputs=(COVERAGE, CELL_WIDTH, CELL_HEIGHT, DISPLACEMENT, SPLIT, POWER)), description="Rectangular buffer corruption with a frame-wide RGB split", toggle=Some(False)
)
JITTER: Final = Socket(key="jitter", kind=bpy.types.NodeSocketFloat, description="Standard deviation of horizontal line displacement as a frame share", min_value=0.0, default_value=0.002)
JITTER_PERIOD: Final = Socket(key="jitter_period", kind=bpy.types.NodeSocketFloat, description="Vertical jitter smoothing period as a frame share", min_value=0.0, default_value=1.0 / 65.0)
BOUNCE: Final = Socket(key="bounce", kind=bpy.types.NodeSocketFloat, description="Greatest vertical frame shift as a frame share", min_value=0.0)
HEAD_SWITCHING: Final = Socket(key="head_switching", kind=bpy.types.NodeSocketFloat, description="Skewed bottom band height as a frame share", min_value=0.0, default_value=0.0176)
SKEW: Final = Socket(key="skew", kind=bpy.types.NodeSocketFloat, description="Peak horizontal head-switching shift at nine tenths of band", default_value=0.05)
TRACKING_SHIFT: Final = Socket(key="tracking_shift", kind=bpy.types.NodeSocketFloat, description="Shift at tracking band center")
TRACKING_HEIGHT: Final = Socket(key="tracking_height", kind=bpy.types.NodeSocketFloat, description="Tracking band height as a frame share", min_value=1e-6, default_value=0.15)
TRACKING_RATE: Final = Socket(key="tracking_rate", kind=bpy.types.NodeSocketFloat, description="Frame heights traveled upward per clock unit", min_value=0.0)
MISTRACKING: Final = Socket(key="mistracking", kind=bpy.types.NodeSocketFloatFactor, description="Luma noise in tracking band")
DROPOUTS: Final = Socket(key="dropouts", kind=bpy.types.NodeSocketFloatFactor, description="Share of dropout-length cells struck per raster line", default_value=0.02)
DROPOUT_LENGTH: Final = Socket(key="dropout_length", kind=bpy.types.NodeSocketFloat, description="Fading dropout cell length as a frame share", min_value=1e-6, default_value=0.04)
TAPE: Final = InterfacePanel.of(
    "tape",
    Interface(inputs=(JITTER, JITTER_PERIOD, BOUNCE, HEAD_SWITCHING, SKEW, TRACKING_SHIFT, TRACKING_HEIGHT, TRACKING_RATE, MISTRACKING, DROPOUTS, DROPOUT_LENGTH)),
    description="Time-base error, head switching, tracking disturbance, and dropouts",
    toggle=Some(False),
)
LUMA_BLUR: Final = Socket(key="luma_blur", kind=bpy.types.NodeSocketFloat, description="Horizontal luma bandwidth blur as a frame share", min_value=0.0, default_value=0.0023)
CHROMA_BLUR: Final = Socket(key="chroma_blur", kind=bpy.types.NodeSocketFloat, description="Horizontal color-difference bandwidth blur as a frame share", min_value=0.0, default_value=0.0073)
CHROMA_VERTICAL: Final = Socket(key="chroma_vertical", kind=bpy.types.NodeSocketFloat, description="Vertical color-difference blur as a frame share", min_value=0.0)
CHROMA_DELAY: Final = Socket(key="chroma_delay", kind=bpy.types.NodeSocketFloat, description="Color-difference offset from luma, right above zero")
SATURATION: Final = Socket(key="saturation", kind=bpy.types.NodeSocketFloat, description="Color-difference gain", min_value=0.0, default_value=1.0)
RINGING: Final = Socket(key="ringing", kind=bpy.types.NodeSocketFloatFactor, description="Second-difference overshoot at luma edges", default_value=0.1)
CROSS_COLOR: Final = Socket(key="cross_color", kind=bpy.types.NodeSocketFloatFactor, description="Fine luma detail decoded as NTSC subcarrier color")
NOISE: Final = Socket(key="noise", kind=bpy.types.NodeSocketFloat, description="Luma noise standard deviation per raster sample", min_value=0.0, default_value=0.02)
CHROMA_NOISE: Final = Socket(key="chroma_noise", kind=bpy.types.NodeSocketFloat, description="Color-difference noise standard deviation per raster sample", min_value=0.0, default_value=0.03)
HUM: Final = Socket(key="hum", kind=bpy.types.NodeSocketFloatFactor, description="Depth of mains hum bar drifting upward")
ECHO: Final = Socket(key="amplitude", kind=bpy.types.NodeSocketFloatFactor, description="Delayed echo strength", default_value=0.1)
DELAY: Final = Socket(key="delay", kind=bpy.types.NodeSocketFloat, description="Horizontal echo offset, right above zero", default_value=0.05)
GHOST: Final = InterfacePanel.of("ghost", Interface(inputs=(ECHO, DELAY)), description="Multipath echo of whole signal", toggle=Some(False))
SIGNAL: Final = InterfacePanel.of(
    "signal",
    Interface(inputs=(LUMA_BLUR, CHROMA_BLUR, CHROMA_VERTICAL, CHROMA_DELAY, SATURATION, RINGING, CROSS_COLOR, NOISE, CHROMA_NOISE, HUM), panels=(GHOST,)),
    description="Analog video bandwidth, Gaussian noise, and carrier disturbances",
    toggle=Some(True),
)
LAYOUTS: Final = MappingProxyType({MenuItem(name="Aperture Grille"): (0.0, 0.0, 0.0), MenuItem(name="Slot Mask"): (1.0 / 3.0, 0.5, 0.0), MenuItem(name="Shadow Mask"): (1.0 / 3.0, 0.0, 0.5)})
CURVATURE: Final = Socket(key="curvature", kind=bpy.types.NodeSocketFloat, description="Screen glass barrel bulge", min_value=0.0, default_value=0.03)
ROLL: Final = Socket(key="roll", kind=bpy.types.NodeSocketFloat, description="Frame heights rolled per clock unit without vertical hold")
COLLAPSE: Final = Socket(key="collapse", kind=bpy.types.NodeSocketFloatFactor, description="Power-off collapse to line, then dot")
RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Gaussian glass blur", min_value=0.0, default_value=0.01)
GLOW: Final = InterfacePanel.of("glow", Interface(inputs=(RADIUS,)), description="Linear screen-glass scattering before scanlines and phosphors", toggle=Some(False))
DARKENING: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloatFactor, description="Darkening between raster lines before mean normalization", default_value=0.4)
INTERLACED: Final = Socket(key="interlaced", kind=bpy.types.NodeSocketBool, description="Light alternate raster fields per pattern")
SCANLINES: Final = InterfacePanel.of("scanlines", Interface(inputs=(DARKENING, INTERLACED)), description="Raster lines the beam draws", toggle=Some(True))
LAYOUT: Final = Socket(key="layout", kind=bpy.types.NodeSocketMenu, description="Phosphor arrangement", default_value=next(iter(LAYOUTS)).name, items=tuple(LAYOUTS))
TRIADS: Final = Socket(key="triads", kind=bpy.types.NodeSocketInt, description="Phosphor triads across frame width", min_value=1, default_value=640)
MASKING: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloatFactor, description="Blend toward mean-one phosphor mask", default_value=0.705394)
PHOSPHORS: Final = InterfacePanel.of("phosphors", Interface(inputs=(LAYOUT, TRIADS, MASKING)), description="Phosphor mask on glass", toggle=Some(False))
DISPLAY: Final = InterfacePanel.of(
    "display",
    Interface(inputs=(CURVATURE, ROLL, COLLAPSE), panels=(GLOW, SCANLINES, PHOSPHORS)),
    description="Picture tube showing a collapsed, glowing, scanned, and masked signal",
    toggle=Some(True),
)

# --- [MODELS] ---------------------------------------------------------------------------


class Compression(msgspec.Struct, frozen=True, kw_only=True):
    """JPEG picture block coding."""

    subsampling: Annotated[Subsampling, msgspec.Meta(description="Chroma resolution relative to luma")] = "4:2:0"
    quality: Annotated[int, msgspec.Meta(ge=1, le=100, description="JPEG quality on IJG scale")] = 60
    generations: Annotated[Count, msgspec.Meta(description="JPEG encode and decode cycles")] = 1
    coded_width: Annotated[int, msgspec.Meta(ge=0, description="Picture width before coding, the input raster's at 0")] = 0

    def applied(self, source: OpenImageIO.ImageBuf) -> Outcome[OpenImageIO.ImageBuf]:
        """Codes straight display RGB through box reduction to the coded width, JPEG generations, and triangle reconstruction."""
        spec = source.spec()
        coded = Some(self.coded_width).filter(bool).map(partial(rescaled, spec))

        def cycled(image: OpenImageIO.ImageBuf) -> Outcome[OpenImageIO.ImageBuf]:
            return (
                pixels(image, Depth.UINT8)
                .bind(lambda codes: generations(numpy.ascontiguousarray(codes), quality=self.quality, subsampling=self.subsampling, count=self.generations))
                .bind(lambda values: located(values, image))
            )

        return (
            coded
            .map(lambda held: resized(source, held, filtername="box"))
            .default_value(Ok(source))
            .bind(cycled)
            .bind(lambda image: coded.map(lambda _: resized(image, spec, filtername="triangle")).default_value(Ok(image)))
        )


class Emulation(CompositorRecord, frozen=True, kw_only=True):
    """Coded, transmitted, taped, received, and displayed video path, the coding rendered on the CPU before the graph reads it."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds corruption, tape, reception, and display after the CPU coding, color differences in BT.601 luma weights at unit swing about zero.

        Args:
            shell: Coded image, camera frame, and parameter group inputs.

        Returns:
            Displayed color.
        """
        source, frame, held = shell.color, shell.space, shell.input
        corrupting, taping, signaling = partial(held, CORRUPTION), partial(held, TAPE), partial(held, SIGNAL)
        seed, lines = held(SEED), held(LINES)
        red_weight, blue_weight = ycbcr_weights("BT.601")
        weights = (red_weight, 1.0 - red_weight - blue_weight, blue_weight)
        time = clocked(held, VIDEO_CLOCK)
        pattern = math("FLOOR", time)
        x, y = frame.fraction["X"], frame.fraction["Y"]
        line = math("FLOOR", y * lines)
        line_cell, sample_cell = xyz(line), xyz(math("FLOOR", x * math("ROUND", lines * frame.extent["X"] / frame.extent["Y"])), line)

        def white(coordinate: Scalar) -> Expr:
            return WhiteNoise(noise_dimensions="4D").node(coordinate, pattern)

        def shifted(image: Scalar, horizontal: Scalar, vertical: Scalar = y, across: Border = Border.CLAMP, up: Border = Border.CLAMP) -> Expr:
            return extended(image, frame.sampled(xyz(horizontal, vertical)), (across, up), clipped=True)

        def banded(image: Scalar, horizontal: Scalar, vertical: Scalar) -> Expr:
            return blurred(image, frame.pixel_size(xyz(horizontal, vertical) * frame.extent))

        def drawn(socket: Socket, lattice: Scalar | tuple[float, ...]) -> Expr:
            return white(vector("ADD", lattice, origin(seed, stream(Emulation, socket.key))))

        def normals(socket: Socket, lattice: Scalar) -> tuple[Expr, Expr, Expr, Expr]:
            axes = vector("ADD", lattice, origin(seed, stream(Emulation, socket.key)))
            first, second, third, fourth = (white(xyz(axes["X"], axes["Y"], index)) for index in range(4))
            return (*gaussian(first, second, EXPRESSIONS), *gaussian(third, fourth, EXPRESSIONS))

        def corrupted(image: Expr) -> Expr:
            cells = drawn(COVERAGE, vector("FLOOR", vector("DIVIDE", frame.point, xyz(corrupting(CELL_WIDTH), corrupting(CELL_HEIGHT), 1.0))))
            tone = cells.at("Color", bpy.types.NodeSocketColor)
            struck = cells < corrupting(COVERAGE)
            cell_x = x + math("MULTIPLY_ADD", tone["Red"], 2.0, -1.0) * corrupting(DISPLACEMENT) * struck
            channels: tuple[Component, ...] = ("Red", "Green", "Blue")
            red, green, blue = (
                shifted(image, math("MULTIPLY_ADD", corrupting(SPLIT), direction, cell_x), across=Border.PERIODIC, up=Border.BLACK)[channel] for channel, direction in zip(channels, (-1.0, 0.0, 1.0))
            )
            luma, blue_difference, red_difference = ycc(rgba(red, green, blue), weights)
            power = 2.0 ** math("MULTIPLY_ADD", tone["Green"], 4.0, -2.0)

            def powered(difference: Expr) -> Expr:
                return mixed(corrupting(POWER) * struck, difference, math("SIGN", difference) * (abs(difference) * 2.0) ** power * 0.5)

            return switched(held(CORRUPTION), image, from_ycc(luma, powered(blue_difference), powered(red_difference), weights))

        def played(image: Expr) -> Expr:
            lower, upper = (Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", frame.fraction), ("Channel", "Green")), socket=socket) for socket in ("Minimum", "Maximum"))
            first, support, rows, taps = canvases(lower, upper, lines, taping(JITTER_PERIOD), EXPRESSIONS)
            padding = support * 2.0
            jitter_canvas, impulse_canvas = (
                Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", xyz(1.0, extent)),), socket="Image", socket_type=bpy.types.NodeSocketColor) for extent in (rows, taps)
            )
            jitter_row, impulse_row = (
                Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", canvas),), socket="Pixel", socket_type=bpy.types.NodeSocketVector)["Y"]
                for canvas in (jitter_canvas, impulse_canvas)
            )
            filtered = xyz(0.0, taping(JITTER_PERIOD) * lines)
            jittered = blurred(normals(JITTER, xyz(jitter_row + (first - support)))[0], filtered)
            impulse = uv_mapped(blurred(blurred(math("COMPARE", impulse_row, padding, 0.0), filtered), filtered), (0.5, 0.5, 1.0), interpolation="Nearest")
            normalized = jittered["Red"] / math("SQRT", impulse["Red"])
            jitter_shift = math("MULTIPLY", uv_mapped(normalized, xyz(0.5, (line - first + support + 0.5) / rows, 1.0), interpolation="Nearest"), taping(JITTER))
            bounce_shift = math("MULTIPLY_ADD", drawn(BOUNCE, (0.0, 0.0, 0.0)), 2.0, -1.0) * taping(BOUNCE)
            head = y / taping(HEAD_SWITCHING)
            head_shift = math("MINIMUM", head / 0.9, math("MULTIPLY_ADD", head, -10.0, 10.0)) * ((1.0 - (y < 0.0)) * (y < taping(HEAD_SWITCHING))) * taping(SKEW)
            tracking = math("MULTIPLY_ADD", abs(math("WRAP", y - math("FRACT", time * taping(TRACKING_RATE)), 0.5, -0.5)) / taping(TRACKING_HEIGHT), -2.0, 1.0, clamp=True)
            picture = shifted(image, x + jitter_shift + head_shift + tracking * taping(TRACKING_SHIFT), y + bounce_shift, up=Border.BLACK)
            luma, blue_difference, red_difference = ycc(picture, weights)
            mistracked = from_ycc(mixed(tracking * taping(MISTRACKING), luma, drawn(MISTRACKING, line_cell)), blue_difference, red_difference, weights)
            position = x / taping(DROPOUT_LENGTH)
            struck = drawn(DROPOUTS, xyz(math("FLOOR", position), line)) < taping(DROPOUTS)
            return switched(held(TAPE), image, mixed((1.0 - math("FRACT", position)) * struck, mistracked, (1.0, 1.0, 1.0)))

        def received(image: Expr) -> Expr:
            luma, blue_difference, red_difference = ycc(image, weights)
            luma_noise, chroma_noises = normals(NOISE, sample_cell), normals(CHROMA_NOISE, sample_cell)
            strength = math("SUBTRACT", luma, banded(luma, 1.0 / 377.0, 0.0)) * signaling(CROSS_COLOR)
            phase = math("MULTIPLY_ADD", x, 188.3, (line + pattern) * 0.5) * 2.0 * numpy.pi
            green, blue = (
                math("MULTIPLY_ADD", noise, signaling(CHROMA_NOISE), math("MULTIPLY_ADD", strength, wave, difference))
                for difference, wave, noise in ((blue_difference, math("COSINE", phase), chroma_noises[0]), (red_difference, math("SINE", phase), chroma_noises[1]))
            )
            band = banded(math("MULTIPLY_ADD", luma_noise[0], signaling(NOISE), luma), signaling(LUMA_BLUR), 0.0)
            chroma = shifted(banded(rgba(green, blue, 0.0), signaling(CHROMA_BLUR), signaling(CHROMA_VERTICAL)), x - signaling(CHROMA_DELAY))
            ringed = (shifted(band, math("MULTIPLY_ADD", signaling(LUMA_BLUR) / 3.0, direction, x)) for direction in (-1.0, 1.0))
            overshoot = -math("MULTIPLY_ADD", band, -2.0, math("ADD", *ringed))
            packed = rgba(math("MULTIPLY_ADD", overshoot, signaling(RINGING), band), chroma["Red"] * signaling(SATURATION), chroma["Green"] * signaling(SATURATION))
            amplitude = signaling(GHOST, ECHO)
            echoed = switched(signaling(GHOST), packed, mixed(amplitude / (amplitude + 1.0), packed, shifted(packed, x - signaling(GHOST, DELAY))))
            loss = math("MULTIPLY_ADD", math("SINE", math("MULTIPLY_ADD", time, -0.002, y) * 2.0 * numpy.pi), 0.5, 0.5) * signaling(HUM)
            return switched(held(SIGNAL), image, from_ycc(echoed["Red"] * (1.0 - loss), echoed["Green"], echoed["Blue"], weights))

        image = received(played(corrupted(source)))
        aspect = frame.extent["X"] / frame.extent["Y"]
        sides, scale = dimensions(source), held(FRAME_SCALE)
        half_x, half_y = (0.5 / (sides[axis] * scale) for axis in ("X", "Y"))
        rolled = extended(image, frame.sampled(xyz(x, math("MULTIPLY_ADD", held(DISPLAY, ROLL), time, y))), (Border.CLAMP, Border.PERIODIC), clipped=True)
        least = 1.0 / lines
        lowered = math("MULTIPLY_ADD", held(DISPLAY, COLLAPSE), -2.0, 1.0)
        height, width = math("MAXIMUM", lowered, least), math("MINIMUM", math("MAXIMUM", lowered + 1.0, least), 1.0)
        at = vector("ADD", vector("DIVIDE", vector("SUBTRACT", frame.fraction, (0.5, 0.5, 0.0)), xyz(width, height, 1.0)), (0.5, 0.5, 0.0))
        collapsed = vector("DIVIDE", extended(rolled, frame.sampled(at), Border.BLACK, clipped=True), width * height)
        radius = frame.pixel_size(xyz(held(DISPLAY, GLOW, RADIUS), held(DISPLAY, GLOW, RADIUS)))
        near = blurred(collapsed, radius)
        glowed = switched(held(DISPLAY, GLOW), collapsed, mixed(0.890909, blurred(near, radius * (4.0, 1.0, 0.0)), near))
        field = math("PINGPONG", math("FLOOR", time), 1.0)

        def scanned_row(sign: float) -> Expr:
            raster = ((math("MULTIPLY_ADD", half_y, sign, y) - 0.5) / height + 0.5) * lines
            return switched(held(DISPLAY, SCANLINES, INTERLACED), raster, (raster + field) * 0.5)

        low, high = scanned_row(-1.0), scanned_row(1.0)
        tau = 2.0 * numpy.pi
        darkening = held(DISPLAY, SCANLINES, DARKENING)
        light = 1.0 - ((math("SINE", high * tau) - math("SINE", low * tau)) / ((high - low) * (2.0 * tau)) + 0.5) * darkening
        scanned = switched(held(DISPLAY, SCANLINES), glowed, vector("SCALE", glowed, light / math("MULTIPLY_ADD", darkening, -0.5, 1.0)))
        geometry = shell.menu(DISPLAY, PHOSPHORS, LAYOUT, cases=LAYOUTS)
        fill = 1.0 - geometry["X"]
        triads = held(DISPLAY, PHOSPHORS, TRIADS)
        rows_per_frame = triads / aspect
        reach = {"x": (x * triads, half_x * triads, geometry["Z"]), "y": (y * rows_per_frame, half_y * rows_per_frame, geometry["Y"])}
        ends = {
            (axis, parity, sign): math("MULTIPLY_ADD", half, sign, math("MULTIPLY_ADD", stagger, parity, center))
            for axis, (center, half, stagger) in reach.items()
            for parity in range(2)
            for sign in (-1.0, 1.0)
        }

        def primitive(at: Expr, gain: Scalar, start: Scalar, span: Scalar) -> Expr:
            whole = math("FLOOR", at / 2.0)
            return math("MULTIPLY_ADD", whole, gain, math("MINIMUM", math("MAXIMUM", math("MULTIPLY_ADD", whole, -2.0, at) - start, 0.0), span))

        def covered(axis: str, parity: int, gain: Scalar, start: Scalar, span: Scalar) -> Expr:
            return primitive(ends[axis, parity, 1.0], gain, start, span) - primitive(ends[axis, parity, -1.0], gain, start, span)

        matrix = {(row, column): covered("y", column, fill, float(row), fill) for row, column in product(range(2), repeat=2)}
        area = reach["y"][1] * 2.0 * (reach["x"][1] * 2.0)
        mask = held(DISPLAY, PHOSPHORS, MASKING)

        def gained(index: int) -> Expr:
            lit = {(row, column): covered("x", row, 1.0 / 3.0, column + index / 3.0, 1.0 / 3.0) * cell for (row, column), cell in matrix.items()}
            integral = lit[0, 0] + lit[0, 1] + (lit[1, 0] + lit[1, 1])
            return math("MULTIPLY_ADD", integral / area / fill * 3.0, mask, 1.0 - mask)

        masked = switched(held(DISPLAY, PHOSPHORS), scanned, vector("MULTIPLY", scanned, rgba(gained(0), gained(1), gained(2))))
        bulge = held(DISPLAY, CURVATURE)
        offset = frame.point * (2.0, 2.0, 0.0) - frame.extent
        stretched = vector("SCALE", offset, math("SQRT", bulge) * 2.0 / (bulge + 1.0))
        real = 1.0 - (vector("LENGTH", stretched) > 1.0)
        lens = vector(
            "MULTIPLY_ADD",
            vector("SCALE", offset / frame.extent, scale),
            where(real, 1.0 / ((bulge + 1.0) * (vector("LENGTH", vector("ADD", stretched, (0.0, 0.0, 1.0))) + 1.0)), 0.0),
            xyz(0.5, 0.5, real),
        )
        return Ok(switched(held(DISPLAY), image, extended(masked, lens, Border.BLACK, clipped=True)))

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        """Codes the captured image before graph evaluation."""

        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            """Accepts the tape canvases of the captured raster and codes the captured display image before the graph.

            Args:
                stage: Captured display image, entry values, camera frame, and scene.

            Returns:
                Coded image while compression is on, else Nothing, or the faults of the entry values, canvas sizes, and coding.
            """
            values, source = stage.values, stage.image

            def fitted(lines: int, period: float) -> Outcome[None]:
                data, camera = stage.rasters
                pitch = data.step[1]
                extent = camera.bounds.top - camera.bounds.bottom
                lower, upper, count, smoothing = (
                    numpy.asarray(item, dtype=numpy.float64)
                    for item in ((data.bounds.bottom + pitch / 2 - camera.bounds.bottom) / extent, (data.bounds.top - pitch / 2 - camera.bounds.bottom) / extent, lines, period)
                )
                _, _, rows, taps = canvases(lower, upper, count, smoothing, numpy)
                return accumulated(capacity(stage.scene, (1, int(size))) for size in (taps, rows)).map(lambda _: None)

            def coded(compression: Compression) -> Outcome[OpenImageIO.ImageBuf]:
                def straight(plane: NDArray[numpy.float32]) -> Outcome[OpenImageIO.ImageBuf]:
                    alpha = plane[..., 3:]
                    return located(plane[..., :3], source).bind(compression.applied).bind(pixels).bind(lambda rgb: located(associated(numpy.concatenate((rgb, alpha), axis=-1)), source))

                return pixels(source).map(unassociated).bind(straight)

            taped = toggled(values, lambda: joined(fitted, value(values, int, LINES), value(values, float, TAPE, JITTER_PERIOD)), TAPE)
            compressed = toggled(values, lambda: decoded(Compression(), values, COMPRESSION.key).bind(coded), COMPRESSION)
            return combined(lambda _taped, compressed: compressed, taped, compressed)

        return prepared

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def canvases[V: Elementwise, B](lower: V, upper: V, lines: V, period: V, ns: Namespace[V, B], /) -> tuple[V, V, V, V]:
    """Tape jitter canvases over the raster lines a frame's data window spans, in any namespace.

    Args:
        lower: Lowest pixel center in camera-height shares.
        upper: Highest pixel center in camera-height shares.
        lines: Raster lines across frame height.
        period: Jitter smoothing period as a frame share.
        ns: Elementwise namespace, numpy on the CPU and `EXPRESSIONS` in a graph.

    Returns:
        First spanned line, smoothing support in lines, then the jitter and impulse canvas heights.
    """
    first, last = (ns.floor(edge * lines) for edge in (lower, upper))
    support = ns.negative(ns.floor(ns.negative(period * lines)))
    return first, support, last - first + 1.0 + support * 2.0, support * 4.0 + 1.0


# --- [COMPOSITION] ----------------------------------------------------------------------

COMPRESSION: Final = InterfacePanel.of("compression", Compression(), toggle=Some(False))
VIDEO_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=24.0))
emulation: Final = CompositorEffect(
    Emulation,
    interface=Interface(inputs=(LINES, SEED), panels=(COMPRESSION, CORRUPTION, TAPE, SIGNAL, DISPLAY, VIDEO_CLOCK)),
    mix=Mix.STRAIGHT,
    scale=EffectScale.FINE,
    synonyms=("crt", "vhs", "tape", "analog", "video", "television", "tv", "scanlines", "phosphor", "retro", "ntsc", "composite", "jpeg", "compression", "glitch", "broadcast", "tube"),
    main=path_key(DISPLAY, SCANLINES, DARKENING),
    usual=(0.1, 0.8),
    derives=(timing,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Compression", "Emulation", "emulation"]
