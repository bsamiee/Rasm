"""Ambient environment and key light settings for Blender previews."""

from collections.abc import Mapping
from functools import partial

import bpy
from expression.extra.result import catch
import msgspec
from rasm.image_data.sources.files import loaded
from rasm.image_data.sources.tags import Tag

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.graphs.topology import Graph
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.records.structs import Case
from rasm.render_sessions.previews.rig import PreviewMesh
from rasm.scene_editing.worlds.shaders import shaders

# --- [TYPES] ----------------------------------------------------------------------------


class White(Case, frozen=True):
    """Uniform white ambient light."""


class Studio(Case, frozen=True, kw_only=True):
    """Blender studio light environment."""

    name: str = "forest.exr"


type Ambient = White | Studio


class PreviewLighting(msgspec.Struct, frozen=True, kw_only=True):
    """Preview surface, ambient, its strength, and the key sun's strength and rotation."""

    surface: PreviewMesh = PreviewMesh.SPHERE
    ambient: Ambient = Studio()
    strength: NonNegative = 1.0
    key: NonNegative = 2.0
    aim: tuple[float, float, float] = (0.9, 0.15, 0.5)

    def prepared(self) -> Outcome[tuple[Graph, tuple[bpy.types.Image, ...]]]:
        """Builds the world graph over its actual studio image or flat white backdrop."""

        def graphed(color: Term, images: tuple[bpy.types.Image, ...]) -> Outcome[tuple[Graph, tuple[bpy.types.Image, ...]]]:
            return shaders(Expr(kind=bpy.types.ShaderNodeBackground, inputs=(("Color", color), ("Strength", self.strength)), socket="Background")).map(lambda graph: (graph, images))

        match self.ambient:
            case White():
                return graphed((1.0, 1.0, 1.0, 1.0), ())
            case Studio(name=name):
                return (
                    context_member(bpy.context, bpy.types.Preferences)
                    .bind(
                        lambda preferences: (
                            catch(lambda: preferences.studio_lights[name], exception=KeyError)()
                            .map_error(partial(Fault.of, Reason.ABSENT, preferences.studio_lights, member=name))
                            .filter_with(lambda light: light.type == "WORLD", lambda _: Fault.of(Reason.ABSENT, preferences.studio_lights, member=name))
                            .map(lambda light: light.path)
                        )
                    )
                    .bind(lambda path: loaded(path, Tag()))
                    .bind(lambda image: graphed(Expr(kind=bpy.types.ShaderNodeTexEnvironment, members={"image": IdName.of(image)}, socket="Color", socket_type=bpy.types.NodeSocketColor), (image,)))
                )

    @property
    def sun(self) -> Mapping[RnaPath, Value]:
        """Key sun at key strength and aim as light object members."""
        return {("data", "energy"): self.key, ("rotation_euler",): self.aim}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ambient", "PreviewLighting", "Studio", "White"]
