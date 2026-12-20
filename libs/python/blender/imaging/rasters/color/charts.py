"""Published color chart chromaticities, perspective chart placement, findings, and StMap patch sampling."""

from collections.abc import Callable, Mapping
from enum import IntEnum
import math
import sys
from types import MappingProxyType
from typing import Annotated, Final, Self

from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.calibration import Colors, validated_colors
from rasm.rasters.color.colorimetry import bradford_matrix, D50_ILLUMINANT_XY, xy_to_xyz, xyy_to_xyz, xyz_to_xyy
from rasm.rasters.color.processors import basis, converted, matrix, WorkingSpace
from rasm.rasters.geometry.frames import Homography, Quad, StMap
from rasm.rasters.geometry.panoramas import PanoramaView
from rasm.records.faults import Outcome
from rasm.records.fields import Case, Frozen

# --- [TYPES] ----------------------------------------------------------------------------

type Finding = Reversed | Skewed | Wide | Clipped

# --- [CONSTANTS] ------------------------------------------------------------------------

COLORCHECKER_CLASSIC_ILLUMINANT: Final[tuple[float, float]] = (0.345702914918791, 0.358538596679933)

COLORCHECKER_CLASSIC_NAMES: Final[tuple[str, ...]] = (
    "dark skin",
    "light skin",
    "blue sky",
    "foliage",
    "blue flower",
    "bluish green",
    "orange",
    "purplish blue",
    "moderate red",
    "purple",
    "yellow green",
    "orange yellow",
    "blue",
    "green",
    "red",
    "yellow",
    "magenta",
    "cyan",
    "white 9.5 (.05 D)",
    "neutral 8 (.23 D)",
    "neutral 6.5 (.44 D)",
    "neutral 5 (.70 D)",
    "neutral 3.5 (1.05 D)",
    "black 2 (1.5 D)",
)

COLORCHECKER_CLASSIC_XYY: Final[NDArray[numpy.float64]] = numpy.array(
    (
        (0.43748359776589135, 0.37852284252367574, 0.09832436104903851),
        (0.4222494414825217, 0.37249368511754133, 0.3362023039946287),
        (0.27614744043207645, 0.2983815721208263, 0.178551934765673),
        (0.37331612820722, 0.45116913568963873, 0.13467926789228754),
        (0.3028905214310583, 0.286286909325318, 0.22871759975296238),
        (0.28640482815577994, 0.3897177845237023, 0.4143554687769077),
        (0.5281477218315832, 0.4053349677195299, 0.3126416158520489),
        (0.23238584983686839, 0.2112037154829227, 0.10910902328342183),
        (0.504447547136753, 0.3270647451424294, 0.18899995604639894),
        (0.3334711475089796, 0.25055230112263344, 0.0627666295512321),
        (0.3988934507833836, 0.5041491488388328, 0.43317594089100103),
        (0.49357600127214574, 0.44428320198333177, 0.4293377577692557),
        (0.2052207685222249, 0.16866547571361887, 0.055962140625000024),
        (0.32303796463349593, 0.5104181832990494, 0.2233437582465455),
        (0.5628723227211951, 0.33556280741805006, 0.12780083497363057),
        (0.4677593492335331, 0.47602443369004865, 0.5992976803066956),
        (0.421310886084705, 0.2669246232731137, 0.18951145768007596),
        (0.20912871882445683, 0.30265801492415445, 0.18060991295576384),
        (0.34891449451162004, 0.364212580001662, 0.8806903202769434),
        (0.3455838580957924, 0.35988061288500306, 0.5899709701921204),
        (0.3441498292049951, 0.3591850701198528, 0.3648652066306788),
        (0.3457692225227178, 0.35909382718958216, 0.19062287543564713),
        (0.34264843258988703, 0.3575835153536729, 0.08817234828393437),
        (0.3437674672618446, 0.356057629662105, 0.03151319430890977),
    ),
    dtype=numpy.float64,
)
COLORCHECKER_CLASSIC_XYY.setflags(write=False)

SPYDERCHECKR_24_PATCHES: Final[tuple[tuple[str, tuple[float, float, float]], ...]] = (
    ("H1 (Bluish Green)", (0.3076822512, 0.4234772396, 0.3374520529)),
    ("H2 (Blue Flower)", (0.2452835592, 0.2348654227, 0.3416765010)),
    ("H3 (Foliage)", (0.1037198781, 0.1279977883, 0.0523456534)),
    ("H4 (Blue Sky)", (0.1692686551, 0.1858660205, 0.2666809013)),
    ("H5 (Light Skin)", (0.3952982368, 0.3553099128, 0.1928659515)),
    ("H6 (Dark Skin)", (0.1113998964, 0.0966807861, 0.0490883941)),
    ("G1 (Orange)", (0.3888763433, 0.2946518384, 0.0431458486)),
    ("G2 (Purplish Blue)", (0.1172593609, 0.1098191865, 0.2771796138)),
    ("G3 (Moderate Red)", (0.2996723782, 0.1951990129, 0.1039804505)),
    ("G4 (Purple)", (0.0917247784, 0.0693130081, 0.1219016829)),
    ("G5 (Yellow Green)", (0.3562702838, 0.4446769162, 0.0880911399)),
    ("G6 (Orange Yellow)", (0.5038320114, 0.4391253963, 0.0603927928)),
    ("F1 (Cyan)", (0.1208589631, 0.1795378021, 0.2854043683)),
    ("F2 (Magenta)", (0.2990686680, 0.1930314394, 0.2271268085)),
    ("F3 (Yellow)", (0.6242483660, 0.6326192430, 0.0712084288)),
    ("F4 (Red)", (0.2194131115, 0.1230703602, 0.0384412857)),
    ("F5 (Green)", (0.1438849866, 0.2259240844, 0.0741006071)),
    ("F6 (Blue)", (0.0669023563, 0.0544993983, 0.2116807502)),
    ("E1 (White 9.5)", (0.8886310787, 0.9226861820, 0.7490419119)),
    ("E2 (Neutral 8)", (0.5669540573, 0.5894253744, 0.4798162851)),
    ("E3 (Neutral 6.5)", (0.3432548507, 0.3572595422, 0.2897947815)),
    ("E4 (Neutral 5)", (0.1838367508, 0.1913948585, 0.1556906989)),
    ("E5 (Neutral 3.5)", (0.0807065939, 0.0838392766, 0.0677486804)),
    ("E6 (Black 2)", (0.0248551698, 0.0258980980, 0.0222499522)),
)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [CHARTS]


class ChartData(Frozen, frozen=True, kw_only=True, eq=False):
    """Published color chart reference chromaticities, illuminant xy, and printed grid shape."""

    name: str
    patches: tuple[str, ...]
    xyy: NDArray[numpy.float64]
    illuminant: tuple[float, float]
    rows: int = 4
    columns: int = 6


class PublishedChart(IntEnum):
    """Published color charts, each holding its reference data in printed grid order."""

    COLORCHECKER_CLASSIC = 1
    SPYDERCHECKR_24 = 2

    @property
    def checker(self) -> ChartData:
        """Published patch chromaticities, illuminant, and grid."""
        return PUBLISHED_CHARTS[self]

    @property
    def neutral(self) -> int:
        """Index of the middle gray patch."""
        return 21

    @property
    def shape(self) -> NDArray[numpy.int64]:
        """Patch columns and rows of chart grid."""
        checker = self.checker
        return numpy.array((checker.columns, checker.rows), dtype=numpy.int64)

    def values(self, config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Colors]:
        """Returns Bradford white-adapted reference patch RGB in explicit `working` space."""
        checker = self.checker
        patches = xyy_to_xyz(checker.xyy)
        white = xy_to_xyz(checker.illuminant)
        return (
            basis(config, working)
            .bind(
                lambda space_basis: converted(
                    config,
                    PyOpenColorIO.GroupTransform([
                        matrix(bradford_matrix(white, space_basis.sum(axis=1))),
                        PyOpenColorIO.GroupTransform([matrix(space_basis)], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE),
                    ]),
                    patches.astype(numpy.float32),
                )
            )
            .bind(validated_colors)
        )


# --- [PLACEMENT]


class Reversed(Case, frozen=True, kw_only=True):
    """Corner order reversing printed grid."""

    area: float


class Skewed(Case, frozen=True, kw_only=True):
    """Corner angles outside sampling limits."""

    narrowest: float
    widest: float


class Wide(Case, frozen=True, kw_only=True):
    """Panorama view wider than field-of-view limit."""

    field_of_view: float


class Clipped(Case, frozen=True, kw_only=True):
    """Patch indices with footprints past clipped source edge."""

    patches: tuple[int, ...]


class ChartPlacement(msgspec.Struct, frozen=True, kw_only=True):
    """Chart corners, patch size, and panorama alignment view, direct sampling while absent."""

    chart: PublishedChart = PublishedChart.COLORCHECKER_CLASSIC
    quad: Quad = Quad()
    footprint: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=1.0)] = 0.8
    panorama: PanoramaView | None = None

    @property
    def footprints(self) -> NDArray[numpy.float64]:
        """Clockwise footprint corners in chart coordinates, top-left patch first."""
        shape = self.chart.shape
        rows, columns = numpy.indices((shape[1], shape[0])).reshape(2, -1)
        centers = (numpy.stack((columns, rows), axis=-1) + 0.5) / shape * (1.0, -1.0) + (0.0, 1.0)
        planar = centers[:, numpy.newaxis] + (Quad().samples[:, :2] - 0.5) * self.footprint / shape
        return numpy.concatenate((planar, numpy.ones_like(planar[..., :1])), axis=-1)

    @property
    def extension(self) -> tuple[OpenImageIO.Wrap, OpenImageIO.Wrap]:
        """Source edge wraps for direct or panorama sampling."""
        return option.of_optional(self.panorama).map(lambda panorama: panorama.source.extension).default_value((OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black))

    @property
    def viewed(self) -> Option[Quad]:
        """Corners in alignment frame, absent while a corner falls behind the panorama view."""
        return (
            option
            .of_optional(self.panorama)
            .map(lambda panorama: Some(panorama.to_view(self.quad.samples)).filter(lambda corners: bool(numpy.all(corners[:, 2] > 0.0))).map(Quad.of))
            .default_value(Some(self.quad))
        )

    @property
    def aligned(self) -> Outcome[Option[Homography]]:
        """Convex chart map in alignment frame, absent for undefined or nonconvex corners."""
        return self.viewed.map(Homography.of).default_value(Ok(NOTHING))

    def mapping(self, homography: Homography) -> Callable[[NDArray[numpy.float64]], NDArray[numpy.float64]]:
        """Returns chart-to-source map for aligned homography."""
        return option.of_optional(self.panorama).map(lambda panorama: lambda samples: panorama.to_panorama(homography.to_image(samples))).default_value(homography.to_image)

    def findings(
        self, aspect: float, /, *, narrowest: float = math.radians(60.0), widest: float = math.radians(120.0), field_of_view: float = math.radians(120.0)
    ) -> Outcome[Option[tuple[Finding, ...]]]:
        """Returns findings against corner angle and panorama field-of-view limits, or absence when chart cannot align."""
        view = option.of_optional(self.panorama).map(lambda panorama: panorama.view)
        clip = numpy.array([axis == OpenImageIO.Wrap.Black for axis in self.extension])

        def listed(homography: Homography) -> tuple[Finding, ...]:
            corners = homography.quad.samples[:, :2] * (view.map(lambda held: held.aspect).default_value(aspect), 1.0)
            following = numpy.roll(corners, -1, axis=0)
            before, after = numpy.roll(corners, 1, axis=0) - corners, following - corners
            angles = numpy.arctan2(numpy.abs(before[:, 0] * after[:, 1] - before[:, 1] * after[:, 0]), numpy.vecdot(before, after))
            least, most = float(angles.min()), float(angles.max())
            area = float((corners[:, 0] * following[:, 1] - corners[:, 1] * following[:, 0]).sum() / 2.0)
            positions = self.mapping(homography)(self.footprints)
            clipped = tuple(numpy.flatnonzero(numpy.any((((positions[..., :2] < 0.0) | (positions[..., :2] > 1.0)) & clip), axis=(1, 2)) | numpy.any(positions[..., 2] <= 0.0, axis=1)).tolist())
            return (
                *((Reversed(area=area),) if area > 0.0 else ()),
                *((Skewed(narrowest=least, widest=most),) if least < narrowest or most > widest else ()),
                *(Wide(field_of_view=held.field_of_view) for held in view.to_list() if held.field_of_view > field_of_view),
                *((Clipped(patches=clipped),) if clipped else ()),
            )

        return self.aligned.map(lambda aligned: aligned.map(listed))

    def means(self, plane: NDArray[numpy.float32]) -> Outcome[Option[tuple[Homography, Colors]]]:
        """Returns the solved chart map and alpha-weighted patch means, or absence when chart cannot align."""
        shape, channels = self.chart.shape, plane.shape[2]
        repeat = numpy.array([axis == OpenImageIO.Wrap.Periodic for axis in self.extension])

        def cells(samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            grid = samples[..., :2] * shape
            return numpy.concatenate(((numpy.floor(grid) + 0.5 + (grid % 1.0 - 0.5) * self.footprint) / shape, samples[..., 2:]), axis=-1)

        def sampled(homography: Homography) -> Outcome[tuple[Homography, Colors]]:
            mapping = self.mapping(homography)
            corners = mapping(Quad().samples)[:, :2]
            edges = numpy.roll(corners, -1, axis=0) - corners
            lengths = numpy.hypot.reduce(numpy.where(repeat, (edges + 0.5) % 1.0 - 0.5, edges) * plane.shape[1::-1], axis=1)
            side = max(1, math.ceil(self.footprint * float(numpy.min((lengths[:2] + lengths[2:]) / (2.0 * shape)))))
            width, height = (int(size) * side for size in shape)

            return (
                StMap
                .bake(width, height, lambda samples: mapping(cells(samples)), self.extension, source_size=(plane.shape[1], plane.shape[0]))
                .warp(plane)
                .map(lambda warped: warped.reshape(shape[1], side, shape[0], side, channels).sum(axis=(1, 3), dtype=numpy.float64).reshape(-1, channels))
                .map(lambda sums: numpy.divide(sums[:, :3], sums[:, 3:], out=numpy.zeros_like(sums[:, :3]), where=sums[:, 3:] > 0.0))
                .bind(validated_colors)
                .map(lambda colors: (homography, colors))
            )

        return self.aligned.bind(lambda aligned: aligned.map(lambda homography: sampled(homography).map(Some)).default_value(Ok(NOTHING)))

    def framed(self, share: float) -> Option[Self]:
        """Returns placement with view framing its corners, or absence for undefined view."""
        return (self.panorama or PanoramaView()).framing(self.quad, share).map(lambda view: msgspec.structs.replace(self, panorama=view))

    def realigned(self, quad: Quad) -> Self:
        """Stores edited alignment-frame corners back in source coordinates."""
        return msgspec.structs.replace(self, quad=option.of_optional(self.panorama).map(lambda panorama: Quad.of(panorama.to_panorama(quad.samples))).default_value(quad))


PUBLISHED_CHARTS: Final[Mapping[PublishedChart, ChartData]] = MappingProxyType({
    PublishedChart.COLORCHECKER_CLASSIC: ChartData(
        name="ColorChecker24 - After November 2014", patches=COLORCHECKER_CLASSIC_NAMES, xyy=COLORCHECKER_CLASSIC_XYY, illuminant=COLORCHECKER_CLASSIC_ILLUMINANT
    ),
    PublishedChart.SPYDERCHECKR_24: ChartData(
        name="SpyderCheckr 24",
        patches=tuple(name for name, _ in SPYDERCHECKR_24_PATCHES),
        xyy=xyz_to_xyy(numpy.array(tuple(row for _, row in SPYDERCHECKR_24_PATCHES), dtype=numpy.float64)),
        illuminant=D50_ILLUMINANT_XY,
    ),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "COLORCHECKER_CLASSIC_ILLUMINANT",
    "COLORCHECKER_CLASSIC_NAMES",
    "COLORCHECKER_CLASSIC_XYY",
    "ChartData",
    "ChartPlacement",
    "Clipped",
    "Finding",
    "PublishedChart",
    "Reversed",
    "Skewed",
    "Wide",
]
