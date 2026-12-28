"""Beauty added up again from the light passes or light groups of a view layer, each under a gain of its own."""

from collections.abc import Callable, Mapping
import functools
from typing import Annotated, Self

from expression import Error, Ok, option
import msgspec

from rasm.compositing.operations.blending import keyed
from rasm.nodes.expressions.values import Expr, Input, math, mix, set_alpha
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Fixed, PanelToggle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier, Unit
from rasm.records.structs import Case
from rasm.render.files.nodes import OutputPorts
from rasm.render.view_layers.passes import Family, PassFlags, PassRequest

# --- [TYPES] ----------------------------------------------------------------------------

type TermFilter = Callable[[Identifier, Expr, Family | None, Expr, Mapping[str, str]], Expr]
type Recombination = Lobes | LightGroups
type Gain = Annotated[float, msgspec.Meta(ge=-32.0, le=32.0, description="Light in stops", extra={"usual": (-3.0, 3.0)})]


class LightTerm(msgspec.Struct, frozen=True, kw_only=True):
    """Light added to the beauty under a gain."""

    use: PanelToggle = True
    gain: Input[Gain] = 0.0

    def gained(self, light: Expr, /) -> Expr:
        """Scales light by the gain, to nothing while the term is off."""
        return light * (math("POWER", 2.0, self.gain) * self.use)


class Occlusion(msgspec.Struct, frozen=True, kw_only=True):
    """Ambient occlusion over the light that surfaces reflect."""

    use: PanelToggle = False
    strength: Input[Unit] = 1.0


class LightGroup(LightTerm, frozen=True, kw_only=True):
    """Light of one light group of the view layer."""

    name: Annotated[str, Fixed]
    tint: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Color multiplying the light", extra={"color": True})] = (1.0, 1.0, 1.0)
    key: Annotated[str, Fixed] = ""


class Lobes(Case, frozen=True, kw_only=True):
    """Light passes of each kind of surface response, with ambient occlusion over them."""

    diffuse: LightTerm = LightTerm()
    glossy: LightTerm = LightTerm()
    transmission: LightTerm = LightTerm()
    volume: LightTerm = LightTerm()
    emission: LightTerm = LightTerm()
    environment: LightTerm = LightTerm()
    occlusion: Occlusion = Occlusion()


class LightGroups(Case, frozen=True, kw_only=True):
    """Light groups of the view layer, each with a tint."""

    groups: tuple[LightGroup, ...] = ()

    def __post_init__(self) -> None:
        """Gives each new group a key of its own."""
        msgspec.structs.force_setattr(self, "groups", keyed(self.groups, lambda _: "group"))

    def synced(self, names: tuple[str, ...], /) -> Self:
        """Returns the groups of a view layer in its order, those it already had with their gain and tint. One new name in the place of a lost one is a rename."""
        held = {group.name: group for group in self.groups}
        lost, new = tuple(name for name in held if name not in names), tuple(name for name in names if name not in held)
        renamed = {new[0]: held[lost[0]]} if len(lost) == len(new) == 1 and tuple(held).index(lost[0]) == names.index(new[0]) else {}
        return msgspec.structs.replace(self, groups=tuple(held.get(name) or (msgspec.structs.replace(renamed[name], name=name) if name in renamed else LightGroup(name=name)) for name in names))


class Recombined(Case, frozen=True, kw_only=True):
    """Beauty of a view layer added up from its light passes or light groups."""

    layer: str
    recombination: Recombination = Lobes()

    def requested(self, flags: PassFlags, /) -> PassRequest:
        """Asks for every pass the sum reads, or for Cycles with light groups."""
        match self.recombination:
            case Lobes():
                return PassRequest(layer=self.layer, passes=frozenset(flag.path for flag in flags.lobes | {flags.emission, flags.environment, flags.occlusion}))
            case LightGroups():
                return PassRequest(layer=self.layer, engines=frozenset({"CYCLES"}))

    def recombined(self, render: Expr, offered: OutputPorts, flags: PassFlags, filtered: TermFilter | None = None, *, transparent: bool = False) -> Outcome[Expr]:
        """Adds the terms up, each filtered before its gain, every control of the recombination reading its socket.

        Returns:
            The sum under the alpha of the layer, the environment left out for a transparent film, or a fault for a pass the layer lacks.
        """
        sockets = {name: render.at(*port) for name, port in offered.items()}
        identifiers = {name: identifier for name, (identifier, _) in offered.items()}

        def socket(name: str) -> Outcome[Expr]:
            return option.of_optional(sockets.get(name)).to_result_with(functools.partial(Fault.of, Reason.ABSENT, tuple(offered), member=name))

        def cleaned(key: Identifier, source: Expr, family: Family | None = None) -> Expr:
            return source if filtered is None else filtered(key, source, family, render, identifiers)

        def total(terms: tuple[Expr, ...], requested: str) -> Outcome[Expr]:
            return Ok(sum(terms[1:], terms[0])) if terms else Error(Fault.of(Reason.ABSENT, tuple(offered), member=requested))

        def surfaces(held: Lobes) -> Outcome[Expr]:
            families = {item_key(member.label.lower()): member for member in Family}
            lit = accumulated(flags.lobed(member, sockets) for member in families.values()).map(
                lambda found: tuple(getattr(held, key).gained(cleaned(key, light, member)) for (key, member), lobe in zip(families.items(), found, strict=True) for light in lobe.to_list())
            )
            direct = (("emission", flags.emission, held.emission), *(() if transparent else (("environment", flags.environment, held.environment),)))
            seen = accumulated(socket(flag.prop.name).map(lambda source: term.gained(cleaned(key, source))) for key, flag, term in direct)

            def occluded(light: Expr, others: tuple[Expr, ...], cover: Expr) -> Expr:
                strength = math("MULTIPLY", held.occlusion.use, held.occlusion.strength)
                return sum(others, mix(strength, light, cover, blend="MULTIPLY"))

            return combined(lit.bind(functools.partial(total, requested=", ".join(families))), seen, socket(flags.occlusion.prop.name).map(functools.partial(cleaned, "occlusion"))).map(occluded)

        match self.recombination:
            case Lobes() as lobes:
                color = surfaces(lobes)
            case LightGroups(groups=groups):
                color = accumulated(socket(f"Combined_{group.name}").map(lambda source: group.gained(mix(1.0, cleaned(group.name, source), group.tint, blend="MULTIPLY"))) for group in groups).bind(
                    functools.partial(total, requested="light groups")
                )
        return combined(socket("Alpha"), color).map(lambda alpha, rgb: set_alpha(rgb, alpha))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightGroup", "LightGroups", "Lobes", "Occlusion", "Recombined"]
