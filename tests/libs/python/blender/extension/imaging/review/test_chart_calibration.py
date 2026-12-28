"""Correct a picture by the color chart photographed in it."""

import bpy
import numpy
import PyOpenColorIO

from rasm.blender_host.addons import Registered
from rasm.rasters.color.charts import PublishedChart
from rasm.review.calibration.charts import Aim, ChartCalibration
from rasm.review.calibration.editing import ChartEditing
from rasm.review.calibration.patches import Charting, PlacedChart
from rasm.review.errors import ReviewReason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_chart_takes_away_the_cast_it_was_photographed_in(registered: Registered, scene: bpy.types.Scene, ocio_config: PyOpenColorIO.Config) -> None:
    """Fit patches seen through a known matrix back to their published colors, whatever space exports use, and refuse a target image that holds another chart."""
    charting = Charting()
    calibration = ChartCalibration(charts=ChartEditing(horizontal="ARROW_LEFTRIGHT", vertical="ARROW_LEFTRIGHT"))
    addon = registered((charting, calibration.charts, calibration))
    linear, chart = ocio_config.getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR), PublishedChart.COLORCHECKER_CLASSIC
    cast = numpy.array([[1.15, -0.08, 0.02], [0.05, 0.92, -0.04], [-0.02, 0.06, 1.08]])
    samples = tuple((red, green, blue) for red, green, blue in (numpy.asarray(settled(chart.values(ocio_config, linear))) @ cast.T).tolist())
    source, other = (bpy.data.images.new(name, width=4, height=4) for name in ("Source", "Other"))
    attached = settled(charting.charts.bound(addon))
    for image, held in ((source, chart), (other, PublishedChart.SPYDERCHECKR_24)):
        settled(charting.placed.write(attached.struct(image), PlacedChart(placement=Charting.centered(held, 1.5), samples=samples, colorspace=linear)))
    chosen = settled(calibration.calibrations.read(addon, scene))
    chosen.source, chosen.image, chosen.target = source, other, Aim.REFERENCE.name
    chosen.space, chosen.normalized, chosen.gain = ocio_config.getCanonicalName(PyOpenColorIO.ROLE_INTERCHANGE_SCENE), False, True

    numpy.testing.assert_allclose(settled(calibration.calibrated(addon, chosen)).calibration.matrix @ cast, numpy.eye(3), atol=1e-3)

    chosen.target = Aim.IMAGE.name
    refused(calibration.calibrated(addon, chosen), ReviewReason.MATCHED)


def test_a_chart_that_moved_is_sampled_again(ocio_config: PyOpenColorIO.Config) -> None:
    """Drop the colors read under the patches once they lie elsewhere."""
    chart = PublishedChart.COLORCHECKER_CLASSIC
    placed = PlacedChart(placement=Charting.centered(chart, 1.5), samples=((0.18, 0.18, 0.18),))
    assert settled(placed.sampled(ocio_config)).is_some()
    assert settled(placed.positioned(Charting.centered(chart, 2.0)).sampled(ocio_config)).is_none()
