"""The classes that hold designs in a .blend file, which every extension offering them registers under the same names, one extension at a time."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from functools import cache
from pathlib import Path
from typing import Final, override

import bpy
from expression import Error

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.classes import registered
from rasm.addons.settings.definitions import property_definitions
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.materials.designs.materials import ATTRIBUTE, MaterialDesign
from rasm.materials.designs.nodes import (
    ControlSocket,
    FieldSocket,
    GroupNode,
    InputSocket,
    MaterialDesignList,
    MaterialDesignPicture,
    MaterialDesignPoint,
    MaterialDesignRecord,
    MaterialDesignResponse,
    MaterialDesignSource,
    MaterialDesignValues,
    OutputNode,
    StageNode,
    SurfaceSocket,
    TREE,
)
from rasm.materials.designs.trees import DesignTree
from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing

# --- [VALUES] ---------------------------------------------------------------------------

_CLASSES: Final[tuple[type, ...]] = (
    MaterialDesignValues,
    MaterialDesignRecord,
    MaterialDesignList,
    MaterialDesignPicture,
    MaterialDesignPoint,
    MaterialDesignResponse,
    MaterialDesignSource,
    SurfaceSocket,
    FieldSocket,
    ControlSocket,
    InputSocket,
    StageNode,
    GroupNode,
    OutputNode,
    DesignTree,
    MaterialDesign,
)

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True)
class _Offer:
    """The classes of one extension, `displaced` those of the extension that held the names before it.

    Each extension carries its own copy of this module, so an offer is found on the tree class Blender holds.
    """

    classes: tuple[type, ...]
    displaced: "_Offer | None"
    withdrawn: bool = False
    _held: ExitStack = field(default_factory=ExitStack)

    def enter(self) -> Outcome[None]:
        """Registers the classes, which Blender then gives every design of the open file."""
        with ExitStack() as stack:

            def attached(_: object, /) -> None:
                setattr(bpy.types.Material, ATTRIBUTE, bpy.props.PointerProperty(type=self.classes[-1], override={"LIBRARY_OVERRIDABLE"}))
                stack.callback(delattr, bpy.types.Material, ATTRIBUTE)

            entered = stack.enter_context(registered(*self.classes)).bind(lambda _: bpy_call(ATTRIBUTE, attached, None))
            if entered.is_ok():
                self._held.push(stack.pop_all())
            return entered

    def leave(self) -> None:
        """Takes the classes off Blender. Designs keep everything they hold until another extension offers them."""
        self._held.close()

    @property
    def standing(self) -> "Iterator[_Offer]":
        """Offers displaced before this one whose extensions are still enabled, the latest first."""
        before = self.displaced
        while before is not None:
            if not before.withdrawn:
                yield before
            before = before.displaced


class Offered(Condition, frozen=True, kw_only=True):
    """Whether the designs of the open file are of this extension's classes."""

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        found = _registered_tree()
        return found is not None and issubclass(found, DesignTree)

    @property
    @override
    def message(self) -> str:
        return "material designs, which another extension offers at the moment"


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def shared_definitions(listing: Callable[[], Outcome[Listing]], /) -> Generator[Outcome[None]]:
    """Registers the classes over the stages of a listing until scope exit.

    A file made under one extension opens under any other that offers designs. Where several are enabled the
    latest holds the classes, and gives them back to the one before when it goes.

    Yields:
        Whether Blender took the classes.
    """
    built = dict[type, type]()
    for kind in _CLASSES:
        fields = {
            name: definition.function(**{**definition.keywords, **({"type": built[target]} if (target := definition.keywords.get("type")) in built else {})})
            for name, definition in property_definitions(kind).items()
        }
        built[kind] = type(kind)(kind.__name__, (kind,), {"__module__": kind.__module__, "__annotations__": fields, "listing": staticmethod(listing)})
    offer = _Offer(tuple(built.values()), getattr(_registered_tree(), "offer", None))
    built[DesignTree].offer = offer
    if offer.displaced is not None:
        offer.displaced.leave()
    try:
        yield offer.enter()
    finally:
        offer.withdrawn = True
        if getattr(_registered_tree(), "offer", offer) is offer:
            offer.leave()
            before = next(offer.standing, None)
            if before is not None:
                before.enter()


def offered_listing() -> Outcome[Listing]:
    """Reads the listing behind the designs of the open file, or answers a fault where no enabled extension offers any."""
    found = _registered_tree()
    listing: Callable[[], Outcome[Listing]] | None = getattr(found, "listing", None)
    return Error(Fault.of(Reason.ABSENT, "Blender", "No enabled extension offers material designs", member=TREE)) if listing is None else listing()


@contextmanager
def _library(addon: Addon, /) -> Generator[Callable[[], Outcome[MaterialLibrary]]]:
    @cache
    def opened() -> Outcome[MaterialLibrary]:
        return MaterialLibrary.open(archives=Path(bpy.utils.extension_path_user(addon.package, path="material_pipelines", create=True)))

    try:
        yield opened
    finally:
        opened.cache_clear()


def _registered_tree() -> type | None:
    found: object = bpy.types.NodeTree.bl_rna_get_subclass_py(TREE)
    return found if isinstance(found, type) else None


# --- [COMPOSITION] ----------------------------------------------------------------------

LIBRARY: Final = Resource[Callable[[], Outcome[MaterialLibrary]]](made=_library)
"""The shader library of each enabled extension, opened when first called and kept until it is disabled."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
