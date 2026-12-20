"""Chart calibration: scene pairing of a sampled source chart with reference values or a second image's chart, shader matrix splice, and LUT/transform exports."""

from collections.abc import Callable
from contextlib import nullcontext
from enum import auto, Enum
from functools import cached_property, partial
import math
from pathlib import Path
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Save
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, ReportEntry
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.forms import Callbacks
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.splice import inserted
from rasm.datablocks.rna.conditions import AllOf, Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import choices, enum_choices
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import grouped
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout, RowContent
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.editors.screens.nodes import NodeEditing
from rasm.materials.surfaces.color import color_matrix
from rasm.rasters.color.calibration import Calibration, Colors
from rasm.rasters.color.charts import PublishedChart
from rasm.rasters.files.luts import LutOutput
from rasm.records.faults import Fault, joined, Outcome
from rasm.records.fields import label
from rasm.render_sessions.calibration.editing import ChartEditing
from rasm.render_sessions.calibration.luts import Baking, extension, Writing
from rasm.render_sessions.calibration.patches import Need, PlacedChart

# --- [TYPES] ----------------------------------------------------------------------------


class Aim(Enum):
    """Colors samples map onto: published chart values in a config colorspace, or a second image's samples."""

    REFERENCE = auto()
    IMAGE = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

KEY: Final = "chart_calibration"
DIRECTIONS: Final = (PyOpenColorIO.TRANSFORM_DIR_FORWARD, PyOpenColorIO.TRANSFORM_DIR_INVERSE)

# --- [MODELS] ---------------------------------------------------------------------------


class Calibrating(bpy.types.PropertyGroup):
    """Scene's calibration pairing and fit choices, its image pointers choosing images holding sampled charts."""

    source: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Source", description="Sampled source image")]
    target: Annotated[str, bpy.props.EnumProperty(name="Target", description="Colors samples map onto", items=enum_choices(Aim))]
    space: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Export Space",
            description="Reference primaries for exported transforms. Live corrections use scene-linear RGB",
            items=lambda _owner, _context: choices(
                (space.getName(), space.getName(), space.getDescription())
                for space in PyOpenColorIO.GetCurrentConfig().getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL)
            ),
            get_transform=lambda _owner, value, is_set: value if is_set else choices(((PyOpenColorIO.GetCurrentConfig().getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR), "", ""),))[0][4],
        ),
    ]
    image: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Image", description="Image source samples map onto")]
    direction: Annotated[
        str,
        bpy.props.EnumProperty(name="Direction", description="Source to target or back", items=choices((name, label(name), "") for name in map(PyOpenColorIO.TransformDirectionToString, DIRECTIONS))),
    ]
    gain: Annotated[bool, bpy.props.BoolProperty(name="Keep Gain", description="Fold exposure gain into transform")]
    normalized: Annotated[bool, bpy.props.BoolProperty(name="Normalize", description="Keep source neutral luma, gain held as exposure", default=True)]
    clamped: Annotated[bool, bpy.props.BoolProperty(name="Clamp", description="Clip exported values to [0, 1]")]


class Calibrated(msgspec.Struct, frozen=True, kw_only=True):
    """Scene calibration choices, the calibration they select, and the fit it came from."""

    chosen: Calibrating
    calibration: Calibration
    fit: Calibration


# --- [SERVICES] -------------------------------------------------------------------------


class ChartCalibration(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Scene calibration over the sampled charts `charts` edits, its fit warned past `ceiling` condition, `actions` drawn beside its file commands, its scene values seeded by `seed`."""

    # --- [STATE]

    charts: ChartEditing
    actions: tuple[RowContent, ...] = ()
    ceiling: float = 1e4
    seed: Option[Callable[[Identity], Outcome[Snapshot]]] = NOTHING
    shader: ClassVar[AllOf] = Setting(
        descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=(bpy.types.ShaderNodeTree.__name__,)
    ) & Setting(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner=("edit_tree",), prop=bpy.types.ID.bl_rna.properties["is_editable"]))

    @cached_property
    def calibrations(self) -> Attachment[Calibrating]:
        """Scene calibration choices, seeded by `seed`, its image pointers choosing sampled charts."""
        return Attachment(
            key="calibration",
            form=Calibrating,
            owner=bpy.types.Scene,
            seed=self.seed,
            callbacks=Some(lambda identity: nullcontext({name: Callbacks[Calibrating](poll=partial(self.charts.charting.sampled, identity)) for name in ("source", "image")})),
        )

    # --- [FITS]

    def conditioned(self, fit: Calibration) -> tuple[ReportEntry, ...]:
        """Warns of a fit conditioned past the ceiling."""
        return (("WARNING", f"Fitted transform poorly conditioned ({fit.condition:.2e}), check chart alignment"),) if fit.condition > self.ceiling else ()

    def calibrated(self, identity: Identity, chosen: Calibrating, *, reference_space: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Calibrated]:
        """Fit the chosen chart in scene RGB, with optional destination primaries for file export."""
        config, target = PyOpenColorIO.GetCurrentConfig(), Aim[chosen.target]
        forward = PyOpenColorIO.TransformDirectionFromString(chosen.direction) == PyOpenColorIO.TRANSFORM_DIR_FORWARD
        linear = PyOpenColorIO.ROLE_SCENE_LINEAR
        target_space = reference_space if target is Aim.REFERENCE else linear

        def held(image: bpy.types.Image | None, role: str) -> Outcome[tuple[bpy.types.Image, PlacedChart]]:
            return option.of_optional(image).to_result_with(lambda: Fault.of(Need.CHOSEN, role)).bind(lambda found: self.charts.charting.record(identity, found).map(lambda record: (found, record)))

        def samples(image: bpy.types.Image, chart: PlacedChart) -> Outcome[Colors]:
            return chart.sampled(config).bind(lambda found: found.to_result_with(lambda: Fault.of(Need.SAMPLED, image.name)))

        def aimed(chart: PublishedChart) -> Outcome[Colors]:
            match target:
                case Aim.REFERENCE:
                    return chart.values(config, target_space)
                case Aim.IMAGE:
                    return (
                        held(chosen.image, "target")
                        .filter_with(lambda pair: pair[1].placement.chart is chart, lambda pair: Fault.of(Need.MATCHED, f"{chart.name}, got {pair[1].placement.chart.name}"))
                        .bind(lambda pair: samples(*pair))
                    )

        def selected(image: bpy.types.Image, chart: PublishedChart, source: Colors, goal: Colors, fit: Calibration) -> Outcome[Calibrated]:
            neutral = chart.neutral
            calibration = fit if forward else fit.inverted
            order = 1 if forward else -1
            first, last = ((source[neutral], linear), (goal[neutral], target_space))[::order]
            normalized = calibration.normalized(first[0], last[0], config, source_space=first[1], target_space=last[1]) if chosen.normalized else Ok(Some(calibration))

            def finished(kept: Calibration) -> Calibrated:
                effective = kept if chosen.gain else msgspec.structs.replace(kept, color_matrix=tuple(map(tuple, kept.matrix.tolist())), exposure=0.0)
                return Calibrated(chosen=chosen, calibration=effective, fit=fit)

            return normalized.bind(lambda found: found.to_result_with(lambda: Fault.of(Need.LIT, image.name))).map(finished)

        def fitted(pair: tuple[bpy.types.Image, PlacedChart]) -> Outcome[Calibrated]:
            image, record = pair
            chart = record.placement.chart

            def fit(source: Colors, goal: Colors) -> Outcome[Calibrated]:
                return Calibration.fit(tuple(zip(source, goal, strict=True))).bind(partial(selected, image, chart, source, goal))

            return joined(fit, samples(image, record), aimed(chart))

        return held(chosen.source, "source").bind(fitted)

    def fitting[T: bpy.types.PropertyGroup](self, call: Call[T]) -> Outcome[Calibrated]:
        """Returns the calling scene's calibration choices with the calibration they fit and its fit."""

        def fit(chosen: Calibrating) -> Outcome[Calibrated]:
            space = chosen.space if isinstance(call.properties, Baking | Writing) else PyOpenColorIO.ROLE_SCENE_LINEAR
            return self.calibrated(call.identity, chosen, reference_space=space)

        return rooted(bpy.types.Scene, call.context).bind(lambda scene: self.calibrations.read(call.identity, scene)).bind(fit)

    # --- [COMMANDS]

    def insert_calibration(self, call: Call[Empty]) -> Outcome[Answer]:
        """Insert calibration matrix after active node, routing each consumer link of its first enabled output through it, every edit rolled back on a fault."""

        def spliced(chosen: NodeEditing, found: Calibrated) -> Outcome[Answer]:
            calibration = found.calibration
            rows = dict(zip(("red", "green", "blue"), map(tuple, calibration.matrix.tolist()), strict=True))
            return chosen.edit(lambda live: inserted(live.tree, live.active, live.cursor, color_matrix.group, call.identity, inputs={**rows, "gain": math.exp2(calibration.exposure)})).map(
                lambda _: Done(notes=(*self.conditioned(found.fit), ("INFO", "Inserted calibration matrix")))
            )

        return self.fitting(call).bind(lambda found: NodeEditing.of(call.context).bind(lambda chosen: spliced(chosen, found)))

    def filed[T: Baking | Writing](self, written: LutOutput, call: Call[T]) -> Outcome[Answer]:
        """Writes the chosen direction's calibration to its direction's destination and its inverse to the other through an output, clamped to the unit range when chosen."""

        def exported(made: Calibrated) -> Outcome[Answer]:
            clamp = (PyOpenColorIO.RangeTransform(minInValue=0.0, maxInValue=1.0, minOutValue=0.0, maxOutValue=1.0),) if made.chosen.clamped else ()
            wanted = PyOpenColorIO.TransformDirectionFromString(made.chosen.direction)
            transform = made.calibration.transform
            directions = (PyOpenColorIO.CombineTransformDirections(wanted, direction) for direction in DIRECTIONS)
            targets = {
                path: PyOpenColorIO.GroupTransform(transforms=[PyOpenColorIO.GroupTransform([transform], direction=direction), *clamp]) for path, direction in zip(call.paths, directions, strict=True)
            }
            return written.written(targets).map(lambda paths: Done(notes=(*self.conditioned(made.fit), *(("INFO", f"Wrote {path}") for path in paths))))

        return self.fitting(call).bind(exported)

    def bake_calibration_lut(self, call: Call[Baking]) -> Outcome[Answer]:
        """Bake forward and inverse calibration LUTs."""
        return self.filed(call.properties.writer(), call)

    def write_calibration(self, call: Call[Writing]) -> Outcome[Answer]:
        """Write forward and inverse calibration transform files."""
        return self.filed(call.properties.writer, call)

    @staticmethod
    def sided(path: Path, _properties: Baking | Writing) -> tuple[Path, ...]:
        """Returns the forward and inverse destinations beside a chosen path."""
        return tuple(path.with_stem(f"{path.stem}_{PyOpenColorIO.TransformDirectionToString(direction)}") for direction in DIRECTIONS)

    @cached_property
    def inserting(self) -> Operator[Empty]:
        """Command splicing the calibration matrix after the active shader node."""
        return Operator.of(Empty, condition=Some(self.shader))(self.insert_calibration)

    @cached_property
    def baking(self) -> Operator[Baking]:
        """Command baking the forward and inverse calibration LUTs."""
        return Operator.of(Baking, invoke=Some(Save[Baking](extensions=extension, destinations=Some(self.sided))), options=frozenset())(self.bake_calibration_lut)

    @cached_property
    def writing(self) -> Operator[Writing]:
        """Command writing the forward and inverse calibration transform files."""
        return Operator.of(Writing, invoke=Some(Save[Writing](extensions=extension, destinations=Some(self.sided))), options=frozenset())(self.write_calibration)

    # --- [SECTIONS]

    def section(self) -> Section:
        """Image editor calibration section: the shown image's chart, the consumer's actions and the file commands, then the scene's calibration fields."""
        return Section(
            key=KEY,
            rows=(*self.charts.rows, Layout(rows=(*self.actions, OperatorButton(target=self.baking), OperatorButton(target=self.writing)), container=Some(grouped))),
            store=Some(Store(attachment=self.calibrations)),
        )

    def node_section(self) -> Section:
        """Node editor matrix splice section, inactive outside an editable shader tree."""
        return Section(
            key=f"{KEY}_node",
            title=Some(label(KEY)),
            rows=(*(Property(target=Member(root=self.calibrations, path=(name,))) for name in ("source", "direction")), OperatorButton(target=self.inserting)),
            condition=Some(self.shader),
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Charts the calibration reads."""
        return (self.charts,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the scene calibration, the matrix group, and the calibration commands."""
        return (self.calibrations, *color_matrix.group.imported_ownership(), self.inserting, self.baking, self.writing)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Aim", "Calibrated", "Calibrating", "ChartCalibration"]
