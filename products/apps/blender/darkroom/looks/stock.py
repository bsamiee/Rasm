"""Stock looks with scene adjustments and optional effects on the finished picture."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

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
from rasm.compositing.stacks.layers import LayerStack, StackLayer
from rasm.compositing.stacks.looks import Look, SceneLook
from rasm.records.names import label
from rasm.records.transactions import unwrap

# --- [VALUES] ---------------------------------------------------------------------------

_OUTLINE: Final = Outline()

# --- [OPERATIONS] -----------------------------------------------------------------------


def _look(name: str, *effects: CompositorRecord | Entry, finish: tuple[CompositorRecord, ...] = ()) -> tuple[str, Look[SceneLook]]:
    """Names a look of one adjustment layer from its effects on scene light, in processing order, and from those on the finished picture, each under the name its menu gives it."""
    layer = StackLayer(name, effects=tuple(held if isinstance(held, Entry) else Entry(held) for held in effects))
    return name, Look(content=SceneLook(stack=LayerStack((layer,)), effects={label(type(record).__name__): Entry(record) for record in finish}))


def _light(stops: float, kelvin: float, /) -> tuple[Exposure, WhiteBalance]:
    return Exposure(stops=stops), WhiteBalance(source=White(temperature=kelvin))


def _grade(contrast: float, *, offset: float = 0.0, gain: tuple[float, float, float] = (1.0, 1.0, 1.0)) -> PrimaryGrade:
    """Primary grade of scene light."""
    return PrimaryGrade(linear=Linear(offset=Shift(master=offset), gain=Gain(color=gain), contrast=Contrast(master=contrast)))


def _vignette(*, size: float, feather: float, amount: float, highlights: float) -> Vignette:
    """Oval vignette."""
    return Vignette(amount=amount, falloff=VignetteFalloff.SHAPED, highlights=highlights, shape=replace(Vignette().shape, size=(size, size), feather=feather))


# --- [COMPOSITION] ----------------------------------------------------------------------

looks: Final[Mapping[str, Look[SceneLook]]] = MappingProxyType(
    dict((
        _look("Daylight", *_light(0.35, 5600.0), _grade(1.04), Saturation(saturation=0.98, vibrance=0.08)),
        _look("Overcast", Entry(Bloom(scatter=0.045, radius=0.26)).mixed(0.45), *_light(0.45, 6200.0), _grade(0.92, offset=0.008), Saturation(saturation=0.84)),
        _look(
            "Dusk",
            Entry(Bloom(scatter=0.06, radius=0.3)).mixed(0.65),
            Entry(_vignette(size=0.44, feather=0.36, amount=0.58, highlights=0.72)).mixed(0.85),
            *_light(0.25, 7400.0),
            _grade(1.08, gain=(1.04, 0.98, 0.91)),
            Saturation(saturation=1.06),
            Entry(FilmGrain(strength=0.035)).mixed(0.45),
        ),
        _look(
            "Night",
            Entry(Bloom(scatter=0.08, radius=0.34)).mixed(0.72),
            Entry(_vignette(size=0.46, feather=0.38, amount=0.45, highlights=0.8)).mixed(0.75),
            *_light(-0.65, 4400.0),
            _grade(1.18, offset=-0.008, gain=(0.9, 0.96, 1.06)),
            Saturation(saturation=0.92),
            Entry(FilmGrain(strength=0.05)).mixed(0.5),
        ),
        _look(
            "Film 500T",
            Entry(Bloom(scatter=0.045, radius=0.16)).mixed(0.5),
            Entry(Halation(radius=0.224, color=(1.0, 0.14, 0.02, 1.0), highlights=replace(Halation().highlights, threshold=1.5, smoothness=0.8))).mixed(0.7),
            *_light(0.35, 5900.0),
            Entry(FilmGrain(strength=0.06)).mixed(0.85),
            unwrap(FilmStock.of(STOCKS["Film"])),
        ),
        _look("Monochrome", TonalZones(contrast=1.12), _grade(1.14), Saturation(saturation=0.0), Entry(FilmGrain(strength=0.03)).mixed(0.35)),
        _look(
            "Cyanotype",
            Exposure(stops=0.25),
            finish=(
                Outline(
                    outer=replace(_OUTLINE.outer, use=False),
                    inner=replace(
                        _OUTLINE.inner,
                        frame_width=0.0022,
                        color=(0.94, 0.97, 1.0, 1.0),
                        crease_angle=replace(_OUTLINE.inner.crease_angle, use=False),
                        contrast=replace(_OUTLINE.inner.contrast, use=True, step=0.08),
                    ),
                    paper=replace(_OUTLINE.paper, use=True, color=(0.09, 0.36, 0.62, 1.0), underlay=0.42, blur=0.012),
                ),
            ),
        ),
        _look(
            "Newsprint",
            Exposure(stops=0.15),
            _grade(1.12),
            finish=(Halftone(ruling=65.0, print_width=33.0, paper=(0.91, 0.86, 0.76, 1.0), ink_lift=0.14, mono=replace(Halftone().mono, color=(0.24, 0.22, 0.2, 1.0), dot_gain=0.25)),),
        ),
        _look("High Key", Entry(Bloom(radius=0.22)).mixed(0.4), *_light(0.85, 5800.0), _grade(0.88, offset=0.015), Saturation(saturation=0.82)),
        _look(
            "Archival Print",
            _grade(0.96, offset=0.012, gain=(1.02, 1.0, 0.96)),
            Saturation(saturation=0.86),
            Entry(FilmGrain(strength=0.035)).mixed(0.4),
            unwrap(FilmStock.of(STOCKS["Film Nostalgia"])),
        ),
        _look("Warm Plaster", Entry(Bloom(scatter=0.035, radius=0.2)).mixed(0.35), *_light(0.3, 7100.0), _grade(0.95, gain=(1.04, 1.0, 0.94)), Saturation(saturation=0.88, vibrance=0.06)),
        _look("Cool Steel", *_light(0.1, 4900.0), TonalZones(contrast=1.1), _grade(1.15, gain=(0.94, 0.98, 1.04)), Saturation(saturation=0.82)),
    ))
)
