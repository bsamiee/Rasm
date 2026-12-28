"""Chart calibration: scene pairing of a sampled source chart with reference values or a second image's chart, shader matrix splice, and LUT/transform exports."""

from collections.abc import Callable
from contextlib import ExitStack
from enum import auto, Enum
from functools import cached_property, partial
import math
from pathlib import Path
from typing import Annotated, ClassVar, Final

import bpy
from expression import Ok, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.operators.file_browser import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult, Report
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import PropertyCallbacks
from rasm.nodes.trees.insertion import insert_group, insert_on_links, select_node
from rasm.compositing.luts.baking import Baking, extension, Writing
from rasm.datablocks.rna.conditions import AllOf, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.forms import Form
from rasm.editors.interface.items import Content, Layout, separator
from rasm.editors.interface.panels import Panel
from rasm.editors.interface.properties import Property
from rasm.editors.screens.node_editor import NodeEditor
from rasm.materials.surfaces.color import color_matrix
from rasm.rasters.color.calibration import Calibration, Colors
from rasm.rasters.color.charts import PublishedChart
from rasm.rasters.files.luts import LutOutput
from rasm.records.transactions import commit
from rasm.records.faults import combined, Fault, Outcome
from rasm.records.names import label
from rasm.review.calibration.editing import ChartEditing
from rasm.review.calibration.patches import Need, PlacedChart

# --- [VALUES] ---------------------------------------------------------------------------

KEY: Final = "chart_calibration"
DIRECTIONS: Final = (PyOpenColorIO.TRANSFORM_DIR_FORWARD, PyOpenColorIO.TRANSFORM_DIR_INVERSE)

# --- [TYPES] ----------------------------------------------------------------------------


class Aim(Enum):
    """Colors samples map onto: published chart values in a config colorspace, or a second image's samples."""

    REFERENCE = auto()
    IMAGE = auto()


class Calibrating(bpy.types.PropertyGroup):
    """Scene's calibration pairing and fit choices, its image pointers choosing images holding sampled charts."""

    source: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Source", description="Sampled source image")]
    target: Annotated[str, bpy.props.EnumProperty(name="Target", description="Colors samples map onto", items=enum_items(Aim))]
    space: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Export Space",
            description="Reference primaries for exported transforms. Live corrections use scene-linear RGB",
            items=lambda _owner, _context: enum_items(
                (space.getName(), space.getName(), space.getDescription())
                for space in PyOpenColorIO.GetCurrentConfig().getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL)
            ),
            get_transform=lambda _owner, value, is_set: value if is_set else enum_items(((PyOpenColorIO.GetCurrentConfig().getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR), "", ""),))[0][4],
        ),
    ]
    image: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Image", description="Image source samples map onto")]
    direction: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Direction", description="Source to target or back", items=enum_items((name, label(name), "") for name in map(PyOpenColorIO.TransformDirectionToString, DIRECTIONS))
        ),
    ]
    gain: Annotated[bool, bpy.props.BoolProperty(name="Keep Gain", description="Fold exposure gain into transform")]
    normalized: Annotated[bool, bpy.props.BoolProperty(name="Normalize", description="Keep source neutral luma, gain held as exposure", default=True)]
    clamped: Annotated[bool, bpy.props.BoolProperty(name="Clamp", description="Clip exported values to [0, 1]")]


class Calibrated(msgspec.Struct, frozen=True, kw_only=True):
    """Scene calibration choices, the calibration they select, and the fit it came from."""

    chosen: Calibrating
    calibration: Calibration
    fit: Calibration


class ChartCalibration(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Scene calibration over the sampled charts `charts` edits, its fit warned past `ceiling` condition, `actions` drawn beside its file commands, its scene values seeded by `seed`."""

    charts: ChartEditing
    actions: tuple[Content, ...] = ()
    ceiling: float = 1e4
    seed: Callable[[Addon], Outcome[Snapshot]] | None = None
    shader: ClassVar[AllOf] = Equals(
        descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=(bpy.types.ShaderNodeTree.__name__,)
    ) & Equals(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner=("edit_tree",), prop=bpy.types.ID.bl_rna.properties["is_editable"]))

    @cached_property
    def calibrations(self) -> Attachment[Calibrating]:
        """Scene calibration choices, seeded by `seed`, its image pointers choosing sampled charts."""
        return Attachment(
            key="calibration",
            form=Calibrating,
            owner=bpy.types.Scene,
            seed=self.seed,
            callbacks=lambda addon: {name: PropertyCallbacks[Calibrating](poll=partial(self.charts.charting.sampled, addon)) for name in ("source", "image")},
        )

    # --- [FITS]

    def conditioned(self, fit: Calibration) -> tuple[Report, ...]:
        """Warns of a fit conditioned past the ceiling."""
        return (("WARNING", f"Fitted transform poorly conditioned ({fit.condition:.2e}), check chart alignment"),) if fit.condition > self.ceiling else ()

    def calibrated(self, addon: Addon, chosen: Calibrating, *, reference_space: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Calibrated]:
        """Fit the chosen chart in scene RGB, with optional destination primaries for file export."""
        config, target = PyOpenColorIO.GetCurrentConfig(), Aim[chosen.target]
        forward = PyOpenColorIO.TransformDirectionFromString(chosen.direction) == PyOpenColorIO.TRANSFORM_DIR_FORWARD
        linear = PyOpenColorIO.ROLE_SCENE_LINEAR
        target_space = reference_space if target is Aim.REFERENCE else linear

        def held(image: bpy.types.Image | None, role: str) -> Outcome[tuple[bpy.types.Image, PlacedChart]]:
            return option.of_optional(image).to_result_with(lambda: Fault.of(Need.CHOSEN, role)).bind(lambda found: self.charts.charting.record(addon, found).map(lambda record: (found, record)))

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

            return combined(samples(image, record), aimed(chart)).bind(fit)

        return held(chosen.source, "source").bind(fitted)

    def fitting[T: bpy.types.PropertyGroup](self, call: Call[T]) -> Outcome[Calibrated]:
        """Returns the calling scene's calibration choices with the calibration they fit and its fit."""

        def fit(chosen: Calibrating) -> Outcome[Calibrated]:
            space = chosen.space if isinstance(call.properties, Baking | Writing) else PyOpenColorIO.ROLE_SCENE_LINEAR
            return self.calibrated(call.addon, chosen, reference_space=space)

        return context_member(call.context, bpy.types.Scene).bind(lambda scene: self.calibrations.read(call.addon, scene)).bind(fit)

    # --- [COMMANDS]

    def insert_calibration(self, call: Call) -> Outcome[OperatorResult]:
        """Insert calibration matrix after active node, routing each consumer link of its first enabled output through it, every edit rolled back on a fault."""

        def spliced(chosen: NodeEditor, found: Calibrated) -> Outcome[OperatorResult]:
            calibration = found.calibration
            rows = dict(zip(("red", "green", "blue"), map(tuple, calibration.matrix.tolist()), strict=True))

            def placed(live: NodeEditor) -> Outcome[bpy.types.Node]:
                after = live.active.to_optional()
                outlet = None if after is None else next((socket for socket in after.outputs if socket.enabled), None)
                values = {**rows, "gain": math.exp2(calibration.exposure)}
                with ExitStack() as rollback:
                    made = insert_group(live.tree, color_matrix.group, call.addon.manifest.id, values, after=after, location=live.cursor, scope=Some(rollback))
                    routed = made if outlet is None else made.bind(partial(insert_on_links, outlet, scope=Some(rollback)))
                    return commit(routed.bind(partial(select_node, scope=Some(rollback))), rollback)

            return chosen.edit(placed).map(
                lambda _: Finished(reports=(*self.conditioned(found.fit), ("INFO", "Inserted calibration matrix")))
            )

        return self.fitting(call).bind(lambda found: NodeEditor.of(call.context).bind(lambda chosen: spliced(chosen, found)))

    def filed[T: Baking | Writing](self, written: LutOutput, call: Call[T]) -> Outcome[OperatorResult]:
        """Writes the chosen direction's calibration to its direction's destination and its inverse to the other through an output, clamped to the unit range when chosen."""

        def exported(made: Calibrated) -> Outcome[OperatorResult]:
            clamp = (PyOpenColorIO.RangeTransform(minInValue=0.0, maxInValue=1.0, minOutValue=0.0, maxOutValue=1.0),) if made.chosen.clamped else ()
            wanted = PyOpenColorIO.TransformDirectionFromString(made.chosen.direction)
            transform = made.calibration.transform
            directions = (PyOpenColorIO.CombineTransformDirections(wanted, direction) for direction in DIRECTIONS)
            targets = {
                path: PyOpenColorIO.GroupTransform(transforms=[PyOpenColorIO.GroupTransform([transform], direction=direction), *clamp]) for path, direction in zip(call.paths, directions, strict=True)
            }
            return written.written(targets).map(lambda paths: Finished(reports=(*self.conditioned(made.fit), *(("INFO", f"Wrote {path}") for path in paths))))

        return self.fitting(call).bind(exported)

    def bake_calibration_lut(self, call: Call[Baking]) -> Outcome[OperatorResult]:
        """Bake forward and inverse calibration LUTs."""
        return self.filed(call.properties.writer(), call)

    def write_calibration(self, call: Call[Writing]) -> Outcome[OperatorResult]:
        """Write forward and inverse calibration transform files."""
        return self.filed(call.properties.writer, call)

    @staticmethod
    def sided(path: Path, _properties: Baking | Writing) -> tuple[Path, ...]:
        """Returns the forward and inverse destinations beside a chosen path."""
        return tuple(path.with_stem(f"{path.stem}_{PyOpenColorIO.TransformDirectionToString(direction)}") for direction in DIRECTIONS)

    @cached_property
    def inserting(self) -> Operator:
        """Command splicing the calibration matrix after the active shader node."""
        return Operator.of(condition=self.shader)(self.insert_calibration)

    @cached_property
    def baking(self) -> Operator[Baking]:
        """Command baking the forward and inverse calibration LUTs."""
        return Operator.of(Baking, invoke=SaveFile[Baking](extensions=extension, destinations=self.sided), options=frozenset())(self.bake_calibration_lut)

    @cached_property
    def writing(self) -> Operator[Writing]:
        """Command writing the forward and inverse calibration transform files."""
        return Operator.of(Writing, invoke=SaveFile[Writing](extensions=extension, destinations=self.sided), options=frozenset())(self.write_calibration)

    # --- [SECTIONS]

    @property
    def panel(self) -> Panel:
        """Image editor calibration panel: the shown image's chart, the consumer's actions and the file commands, then the scene's calibration fields."""
        return Panel(
            key=KEY,
            items=(*self.charts.rows, Layout(separator("LINE"), Layout.grid(*self.actions, Button(self.baking), Button(self.writing), align=True)), Form(self.calibrations)),
            default_closed=True,
        )

    @property
    def node_panel(self) -> Panel:
        """Node editor matrix splice panel, inactive outside an editable shader tree."""
        return Panel(
            key=f"{KEY}_node",
            title=label(KEY),
            items=(*(Property(DataPath(self.calibrations, name)) for name in ("source", "direction")), Button(self.inserting)),
            active=self.shader,
            default_closed=True,
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Charts the calibration reads."""
        return (self.charts,)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the scene calibration, the matrix group, and the calibration commands."""
        return (self.calibrations, *color_matrix.group.imported_ownership(), self.inserting, self.baking, self.writing)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Aim", "Calibrated", "Calibrating", "ChartCalibration"]
