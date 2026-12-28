"""Darkroom curated look catalog, each an adjustment layer and the effects on the finished picture over it: Daylight, Overcast, Dusk, Night, Film 500T, Monochrome, Cyanotype, Newsprint, High Key, Archival Print, Warm Plaster, and Cool Steel."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
from msgspec.structs import replace

from rasm.compositing.effects.camera.glare import Bloom
from rasm.compositing.effects.camera.lens import Vignette, VignetteFalloff
from rasm.compositing.effects.color.exposure import Exposure
from rasm.compositing.effects.color.primary import Contrast, Gain, Linear, PrimaryGrade, Saturation, Shift, TonalZones, White, WhiteBalance
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.film.grain import FilmGrain
from rasm.compositing.effects.film.halation import Halation
from rasm.compositing.effects.film.stocks import FilmStock, STOCKS
from rasm.compositing.effects.filters.outline import Outline
from rasm.compositing.effects.halftone import Halftone
from rasm.compositing.operations.blending import Blend
from rasm.compositing.stacks.layers import Adjustment, LayerStack, StackLayer
from rasm.compositing.stacks.looks import Look, SceneLook
from rasm.records.names import label

# --- [VALUES] ---------------------------------------------------------------------------

OUTLINE: Final = Outline()

# --- [OPERATIONS] -----------------------------------------------------------------------


def authored_look(name: str, *effects: CompositorRecord | Entry, finish: tuple[CompositorRecord, ...] = ()) -> tuple[str, Look[SceneLook]]:
    """Names a look of one adjustment layer from its effects on scene light, in processing order, and from those on the finished picture, each under the name its menu gives it."""
    layer = StackLayer(name, Adjustment(), tuple(held if isinstance(held, Entry) else Entry(held) for held in effects))
    return name, Look(content=SceneLook(stack=LayerStack((layer,)), effects={label(type(record).__name__): Entry(record) for record in finish}))


def mixed(record: CompositorRecord, opacity: float) -> Entry:
    """Effect at an opacity."""
    return Entry(record, blend=Blend(opacity=opacity))


def film(name: str) -> FilmStock:
    """Film stock of a name, as its published values develop."""
    match FilmStock.of(STOCKS[name]):
        case Ok(record):
            return record
        case Error(faults):
            raise LookupError(name, faults)


def balanced(temperature: float) -> WhiteBalance:
    """White balance for a light of a color temperature."""
    return WhiteBalance(source=White(temperature=temperature))


def graded(contrast: float, *, offset: float = 0.0, gain: tuple[float, float, float] = (1.0, 1.0, 1.0)) -> PrimaryGrade:
    """Primary grade of scene light."""
    return PrimaryGrade(linear=Linear(offset=Shift(master=offset), gain=Gain(color=gain), contrast=Contrast(master=contrast)))


def shaded_corners(*, size: float, feather: float, amount: float, highlights: float) -> Vignette:
    """Oval vignette."""
    return Vignette(amount=amount, falloff=VignetteFalloff.SHAPED, highlights=highlights, shape=replace(Vignette().shape, size=(size, size), feather=feather))


# --- [COMPOSITION] ----------------------------------------------------------------------

looks: Final[Mapping[str, Look[SceneLook]]] = MappingProxyType(
    dict((
        authored_look("Daylight", Exposure(stops=0.35), balanced(5600.0), graded(1.04), Saturation(saturation=0.98, vibrance=0.08)),
        authored_look("Overcast", mixed(Bloom(scatter=0.045, radius=0.26), 0.45), Exposure(stops=0.45), balanced(6200.0), graded(0.92, offset=0.008), Saturation(saturation=0.84)),
        authored_look(
            "Dusk",
            mixed(Bloom(scatter=0.06, radius=0.3), 0.65),
            mixed(shaded_corners(size=0.44, feather=0.36, amount=0.58, highlights=0.72), 0.85),
            Exposure(stops=0.25),
            balanced(7400.0),
            graded(1.08, gain=(1.04, 0.98, 0.91)),
            Saturation(saturation=1.06),
            mixed(FilmGrain(strength=0.035), 0.45),
        ),
        authored_look(
            "Night",
            mixed(Bloom(scatter=0.08, radius=0.34), 0.72),
            mixed(shaded_corners(size=0.46, feather=0.38, amount=0.45, highlights=0.8), 0.75),
            Exposure(stops=-0.65),
            balanced(4400.0),
            graded(1.18, offset=-0.008, gain=(0.9, 0.96, 1.06)),
            Saturation(saturation=0.92),
            mixed(FilmGrain(strength=0.05), 0.5),
        ),
        authored_look(
            "Film 500T",
            mixed(Bloom(scatter=0.045, radius=0.16), 0.5),
            mixed(Halation(radius=0.224, color=(1.0, 0.14, 0.02, 1.0), highlights=replace(Halation().highlights, threshold=1.5, smoothness=0.8)), 0.7),
            Exposure(stops=0.35),
            balanced(5900.0),
            mixed(FilmGrain(strength=0.06), 0.85),
            film("Film"),
        ),
        authored_look("Monochrome", TonalZones(contrast=1.12), graded(1.14), Saturation(saturation=0.0), mixed(FilmGrain(strength=0.03), 0.35)),
        authored_look(
            "Cyanotype",
            Exposure(stops=0.25),
            finish=(
                Outline(
                    outer=replace(OUTLINE.outer, use=False),
                    inner=replace(
                        OUTLINE.inner,
                        frame_width=0.0022,
                        color=(0.94, 0.97, 1.0, 1.0),
                        crease_angle=replace(OUTLINE.inner.crease_angle, use=False),
                        contrast=replace(OUTLINE.inner.contrast, use=True, step=0.08),
                    ),
                    paper=replace(OUTLINE.paper, use=True, color=(0.09, 0.36, 0.62, 1.0), underlay=0.42, blur=0.012),
                ),
            ),
        ),
        authored_look(
            "Newsprint",
            Exposure(stops=0.15),
            graded(1.12),
            finish=(Halftone(ruling=65.0, print_width=33.0, paper=(0.91, 0.86, 0.76, 1.0), ink_lift=0.14, mono=replace(Halftone().mono, color=(0.24, 0.22, 0.2, 1.0), dot_gain=0.25)),),
        ),
        authored_look("High Key", mixed(Bloom(radius=0.22), 0.4), Exposure(stops=0.85), balanced(5800.0), graded(0.88, offset=0.015), Saturation(saturation=0.82)),
        authored_look("Archival Print", graded(0.96, offset=0.012, gain=(1.02, 1.0, 0.96)), Saturation(saturation=0.86), mixed(FilmGrain(strength=0.035), 0.4), film("Film Nostalgia")),
        authored_look(
            "Warm Plaster", mixed(Bloom(scatter=0.035, radius=0.2), 0.35), Exposure(stops=0.3), balanced(7100.0), graded(0.95, gain=(1.04, 1.0, 0.94)), Saturation(saturation=0.88, vibrance=0.06)
        ),
        authored_look("Cool Steel", Exposure(stops=0.1), balanced(4900.0), TonalZones(contrast=1.1), graded(1.15, gain=(0.94, 0.98, 1.04)), Saturation(saturation=0.82)),
    ))
)
