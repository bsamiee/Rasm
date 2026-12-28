"""Beauty recombination from render pass lobes or light groups."""

from collections.abc import Callable, Mapping
import functools
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.render_layers.nodes import OutputPorts
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.terms import Expr, math, mixed
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.structs import Case
from rasm.render_outputs.view_layers.passes import EMISSION, ENVIRONMENT, Family, lobed, OCCLUSION, PassFlags, PassRequest
from rasm.scene_editing.lights.groups import LightGroupEdits

# --- [VALUES] ---------------------------------------------------------------------------

GAIN: Final = Socket(key="gain", kind=bpy.types.NodeSocketFloat, min_value=-32.0, max_value=32.0)
STRENGTH: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloatFactor, description="Ambient occlusion strength over family light", default_value=1.0)
TINT: Final = Socket(key="tint", kind=bpy.types.NodeSocketColor, description="Color multiplying group light", default_value=(1.0, 1.0, 1.0, 1.0))
OCCLUSION_PANEL: Final[Identifier] = "occlusion"
GROUP: Final[Identifier] = "group"

# --- [TYPES] ----------------------------------------------------------------------------

type LightPass = Family | Descriptor
type TermFilter = Callable[[Identifier, Expr, Option[Family], Expr, Mapping[str, str]], Expr]
type Recombination = Lobes | LightGroups

TERMS: Final[tuple[tuple[Identifier, LightPass, str], ...]] = (
    *((member.label.lower(), member, f"{member.label} light gain") for member in Family),
    ("emission", EMISSION, "Gain of emitters seen by camera"),
    ("environment", ENVIRONMENT, "Gain of background seen by camera, dropped under transparent film"),
)


class Lobes(Case, frozen=True, kw_only=True):
    """Light passes rebuilt under one gain per summed term and ambient occlusion, each term's panel toggling it."""


class LightGroups(Case, frozen=True, kw_only=True):
    """Light-group passes summed under group gains and tints, one panel per group in order."""

    groups: tuple[str, ...] = ()


class Recombined(Case, frozen=True, kw_only=True):
    """View layer's light passes or light groups recombined into beauty."""

    layer: str
    recombination: Recombination = Lobes()

    @property
    def interface(self) -> Interface:
        """Gain panels of the summed terms, each panel's toggle keeping its term."""
        match self.recombination:
            case Lobes():
                return Interface(
                    panels=(
                        *(
                            InterfacePanel.of(key, Interface(inputs=(msgspec.structs.replace(GAIN, description=f"{description} in stops"),)), description=description, toggle=Some(True))
                            for key, _, description in TERMS
                        ),
                        InterfacePanel.of(OCCLUSION_PANEL, Interface(inputs=(STRENGTH,)), description="Ambient occlusion over family light", toggle=Some(False)),
                    )
                )
            case LightGroups(groups=groups):
                return Interface(
                    panels=tuple(
                        InterfacePanel.of(
                            item_key(GROUP, index),
                            Interface(inputs=(msgspec.structs.replace(GAIN, description="Group light in stops"), TINT)),
                            name=name,
                            description="View layer light group",
                            toggle=Some(True),
                        )
                        for index, name in enumerate(groups, 1)
                    )
                )

    def requested(self, flags: PassFlags) -> PassRequest:
        """Requests every family, term, and occlusion pass flag, or Cycles for light groups."""
        match self.recombination:
            case Lobes():
                return PassRequest(layer=self.layer, flags=flags.lobes | {held for _, held, _ in TERMS if isinstance(held, Descriptor)} | {OCCLUSION})
            case LightGroups():
                return PassRequest(layer=self.layer, condition=LightGroupEdits.cycles)

    def synced(self, names: tuple[str, ...]) -> Self:
        """Holds the given light group names in order."""
        match self.recombination:
            case LightGroups():
                return msgspec.structs.replace(self, recombination=LightGroups(groups=names))
            case Lobes():
                return self

    def recombined(
        self, outer: Callable[[Identifier], Expr], render: Expr, scene: bpy.types.Scene, offered: OutputPorts, flags: PassFlags, lobe: NodeGroup, filtered: Option[TermFilter] = NOTHING
    ) -> Outcome[Expr]:
        """Recombine the passes with the layer's original alpha, filtering each term before gain and omitting the environment for transparent film."""
        sockets = {name: render.at(*port) for name, port in offered.items()}
        identifiers = {name: identifier for name, (identifier, _) in offered.items()}

        def socket(name: str) -> Outcome[Expr]:
            return option.of_optional(sockets.get(name)).to_result_with(functools.partial(Fault.of, Reason.ABSENT, tuple(offered), member=name))

        def guided(key: Identifier, source: Expr, family: Option[Family] = NOTHING) -> Expr:
            return filtered.map(lambda term: term(key, source, family, render, identifiers)).default_value(source)

        def gained(key: Identifier, source: Expr) -> Expr:
            return source * (math("POWER", 2.0, outer(item_key(key, GAIN.key))) * outer(key))

        def total(terms: tuple[Expr, ...], requested: Identifier) -> Outcome[Expr]:
            return Ok(sum(terms[1:], terms[0])) if terms else Error(Fault.of(Reason.ABSENT, tuple(offered), member=requested))

        def finished(color: Outcome[Expr]) -> Outcome[Expr]:
            return combined(socket("Alpha"), color).map(lambda alpha, rgb: with_alpha(rgb, alpha))

        match self.recombination:
            case Lobes():
                kept = tuple((key, held) for key, held, _ in TERMS if not (held is ENVIRONMENT and scene.render.film_transparent))
                families = tuple((key, held) for key, held in kept if isinstance(held, Family))

                def lobes(held: tuple[Expr, ...]) -> Outcome[Expr]:
                    *other, occlusion = held
                    lighting = tuple(gained(key, guided(key, source, Some(family))) for key, family in families for source in lobed(flags.families[family], sockets, lobe).to_list())
                    strength = math("MULTIPLY", outer(OCCLUSION_PANEL), outer(item_key(OCCLUSION_PANEL, STRENGTH.key)))
                    return finished(total(lighting, ", ".join(key for key, _ in families)).map(lambda lit: sum(other, mixed(strength, lit, occlusion, blend="MULTIPLY"))))

                terms = (socket(held.prop.name).map(lambda node: gained(key, guided(key, node))) for key, held in kept if isinstance(held, Descriptor))
                occluded = socket(OCCLUSION.prop.name).map(lambda node: guided(OCCLUSION_PANEL, node))
                return accumulated((*terms, occluded)).bind(lobes)

            case LightGroups(groups=groups):

                def grouped(found: tuple[Expr, ...]) -> Outcome[Expr]:
                    return finished(
                        total(
                            tuple(
                                gained(item_key(GROUP, index), mixed(1.0, guided(name, source), outer(item_key(GROUP, index, TINT.key)), blend="MULTIPLY"))
                                for index, (name, source) in enumerate(zip(groups, found, strict=True), 1)
                            ),
                            "groups",
                        )
                    )

                return accumulated(socket(f"Combined_{name}") for name in groups).bind(grouped)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TERMS", "LightGroups", "LightPass", "Lobes", "Recombination", "Recombined", "TermFilter"]
