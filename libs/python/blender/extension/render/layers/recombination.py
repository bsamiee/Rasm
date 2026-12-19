"""Beauty recombination from render pass lobes or light groups."""

from collections.abc import Callable, Mapping
import functools
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Case

from ...data.lifecycle.identity import Key
from ...data.rna.descriptors import Descriptor
from ...nodes.groups import built, placed
from ...nodes.interface import Interface, InterfacePanel, item_key, Socket
from ...nodes.reconcile import NodeGroup
from ...nodes.terms import Expr, group_input, math, mixed, Term
from ...scene.lights.groups import LightGroupEdits
from ..compositor.color_ops import with_alpha
from .passes import EMISSION, ENVIRONMENT, Family, LightSlot, OCCLUSION, PassFlags, PassRequest

type LightPass = Family | Descriptor


type Recombination = Lobes | LightGroups


type TermFilter = Callable[[Key, Expr, Option[Family], Expr, Mapping[str, str]], Expr]


TERMS: Final[tuple[tuple[Key, LightPass, str], ...]] = (
    ("diffuse", Family.DIFFUSE, "Diffuse light gain"),
    ("glossy", Family.GLOSSY, "Glossy light gain"),
    ("transmission", Family.TRANSMISSION, "Transmitted light gain"),
    ("volume", Family.VOLUME, "Volume light gain"),
    ("emission", EMISSION, "Gain of emitters seen by camera"),
    ("environment", ENVIRONMENT, "Gain of background seen by camera, dropped under transparent film"),
)


GAIN: Final = Socket(key="gain", kind=bpy.types.NodeSocketFloat, min_value=-32.0, max_value=32.0)


STRENGTH: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloatFactor, description="Ambient occlusion strength over family light", default_value=1.0)


TINT: Final = Socket(key="tint", kind=bpy.types.NodeSocketColor, description="Color multiplying group light", default_value=(1.0, 1.0, 1.0, 1.0))


OCCLUSION_PANEL: Final[Key] = "occlusion"


GROUP: Final[Key] = "group"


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
                passes = frozenset().union(*(slot for _, held, _ in TERMS if isinstance(held, Family) for slot in flags.families[held].values()))
                return PassRequest(layer=self.layer, flags=passes | {held for _, held, _ in TERMS if isinstance(held, Descriptor)} | {OCCLUSION})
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
        self, outer: Callable[[Key], Expr], render: Expr, scene: bpy.types.Scene, offered: Mapping[str, str], flags: PassFlags, lobe: NodeGroup, filtered: Option[TermFilter] = NOTHING
    ) -> Outcome[Expr]:
        """Builds beauty with render alpha from the layer's Render Layers node, each term gained and, under a term filter, filtered before it sums.

        Args:
            outer: Group input of an interface key under the source.
            render: Render Layers node of the source view layer.
            scene: Scene whose transparent film drops the environment term.
            offered: Socket identifier per enabled Render Layers output name.
            flags: Pass flags naming each family's Render Layers outputs.
            lobe: Shared lobe total group.
            filtered: Filter of each term by key, pass, family, and the Render Layers source and output identifiers its guides read.

        Returns:
            `Ok` of beauty with render alpha. `Error` of every absent pass and `absent` naming the sum when no term is offered.
        """
        sockets = {name: render.at(identifier, bpy.types.NodeSocketColor) for name, identifier in offered.items()}

        def socket(name: str) -> Outcome[Expr]:
            return option.of_optional(sockets.get(name)).to_result_with(functools.partial(Fault.of, Reason.ABSENT, tuple(offered), member=name))

        def gained(source: Expr, key: Key) -> Expr:
            return source * (math("POWER", 2.0, outer(item_key(key, GAIN.key))) * outer(key))

        def total(terms: tuple[Expr, ...], requested: Key) -> Outcome[Expr]:
            return Ok(sum(terms[1:], terms[0])) if terms else Error(Fault.of(Reason.ABSENT, tuple(offered), member=requested))

        def finished(terms: tuple[tuple[Key, Expr, Option[Family]], ...], recombine: Callable[[Mapping[Key, Expr]], Outcome[Expr]]) -> Outcome[Expr]:
            picked = filtered.map(lambda term: {key: term(key, source, family, render, offered) for key, source, family in terms}).default_with(lambda: {key: source for key, source, _ in terms})
            return combined(lambda alpha, color: with_alpha(color, alpha), socket("Alpha"), recombine(picked))

        match self.recombination:
            case Lobes():
                kept = tuple((key, held) for key, held, _ in TERMS if not (held is ENVIRONMENT and scene.render.film_transparent))
                families = tuple((key, held) for key, held in kept if isinstance(held, Family))

                def term(key: Key, held: LightPass) -> Option[Outcome[tuple[Key, Expr, Option[Family]]]]:
                    match held:
                        case Descriptor():
                            return Some(socket(held.prop.name).map(lambda node: (key, node, NOTHING)))
                        case family:
                            return lobed(flags.families[family], sockets, lobe).map(lambda node: Ok((key, node, Some(family))))

                def lobes(terms: Mapping[Key, Expr]) -> Outcome[Expr]:
                    strength = math("MULTIPLY", outer(OCCLUSION_PANEL), outer(item_key(OCCLUSION_PANEL, STRENGTH.key)))
                    light = total(tuple(gained(terms[key], key) for key, _ in families if key in terms), ", ".join(key for key, _ in families))
                    return light.map(lambda lit: sum((gained(terms[key], key) for key, held in kept if not isinstance(held, Family)), mixed(strength, lit, terms[OCCLUSION_PANEL], blend="MULTIPLY")))

                occluded = socket(OCCLUSION.prop.name).map(lambda source: (OCCLUSION_PANEL, source, NOTHING))
                return accumulated((*(answer for key, held in kept for answer in term(key, held).to_list()), occluded)).bind(lambda terms: finished(terms, lobes))
            case LightGroups(groups=groups):

                def grouped(terms: Mapping[Key, Expr]) -> Outcome[Expr]:
                    tinted = tuple(gained(mixed(1.0, terms[name], outer(item_key(GROUP, index, TINT.key)), blend="MULTIPLY"), item_key(GROUP, index)) for index, name in enumerate(groups, 1))
                    return total(tinted, "groups")

                return accumulated(socket(f"Combined_{name}") for name in groups).bind(lambda found: finished(tuple((name, source, NOTHING) for name, source in zip(groups, found)), grouped))


SOCKET_ALIASES: Final[Mapping[str, str]] = MappingProxyType({"use_pass_volume_direct": "Volume Direct"})


def lobe_group() -> Outcome[NodeGroup]:
    """Builds shared lobe total group, `(direct + indirect) * color`."""
    interface = Interface(
        outputs=(Socket(key="total", kind=bpy.types.NodeSocketColor),),
        inputs=tuple(Socket(key=slot, kind=bpy.types.NodeSocketColor, default_value=(1.0, 1.0, 1.0, 1.0) if slot is LightSlot.COLOR else (0.0, 0.0, 0.0, 1.0)) for slot in LightSlot),
    )
    terms = {slot: group_input(slot, bpy.types.NodeSocketColor) for slot in LightSlot}
    return built("lobe_total", interface, {"total": (terms[LightSlot.DIRECT] + terms[LightSlot.INDIRECT]) * terms[LightSlot.COLOR]}, bpy.types.CompositorNodeTree)


def lobed(slots: Mapping[LightSlot, frozenset[Descriptor]], offered: Mapping[str, Term], group: NodeGroup, *, lighting: frozenset[LightSlot] = frozenset(LightSlot)) -> Option[Expr]:
    """Places the lobe group over offered pass sockets, absent without a selected direct or indirect output."""

    def socket_names(flag: Descriptor) -> tuple[str, ...]:
        alias = SOCKET_ALIASES.get(flag.prop.identifier)
        return (flag.prop.name, alias) if alias is not None and alias != flag.prop.name else (flag.prop.name,)

    linked: dict[str, Term] = {
        slot: offered[name]
        for slot, flags in slots.items()
        if slot in lighting or slot is LightSlot.COLOR
        for name in sorted({candidate for flag in flags for candidate in socket_names(flag)})
        if name in offered
    }
    return Some(placed(group, linked, "total")) if linked.keys() & {LightSlot.DIRECT, LightSlot.INDIRECT} else NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TERMS", "LightGroups", "Lobes", "Recombination", "Recombined", "TermFilter", "lobe_group", "lobed"]
