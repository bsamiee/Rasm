"""Image format settings records, File Output node items with the names the host stores, and written file storage."""

from collections.abc import Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from types import MappingProxyType
from typing import ClassVar, Final, override, Self, TYPE_CHECKING

import bpy
from expression import Error, Ok, Option, option, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.imaging.files.buffers import Depth
from rasm.records import accumulated, Fault, Outcome, Reason, transfer
from rasm.rendering.outputs import Output

from ...commands.operators import answered
from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.reports import Refusal
from ...data._rna.descriptors import converted_value, Descriptor, differing, Value
from ...data._rna.paths import rna_definition, RnaPath, rooted, Struct
from ...data._rna.snapshots import assigned, Snapshot, SNAPSHOT_DECODER
from ...nodes._desired import ItemContent, member_paths
from ...nodes._trees import matched_items, nested, ordered_items
from ...settings._presets import Preset
from ...ui._layout.values import Listing
from .._color.spaces import DisplaySettings, Settings, ViewSettings

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [CONSTANTS] ------------------------------------------------------------------------

EXR: Final = frozenset({"OPEN_EXR", "OPEN_EXR_MULTILAYER"})
_EXTENSIONS: Final = MappingProxyType({
    item.identifier: suffix
    for item in Descriptor.of(bpy.types.ImageFormatSettings, ("file_format",), bpy.types.EnumProperty).prop.enum_items
    for _, _, suffix in (item.name.removesuffix(")").partition("("),)
    if suffix
})

# --- [MODELS] ---------------------------------------------------------------------------


class Colorspace(Settings, frozen=True, kw_only=True):
    """`ColorManagedInputColorspaceSettings` members."""

    name: str | msgspec.UnsetType = msgspec.UNSET


class Stereo3dFormat(Settings, frozen=True, kw_only=True):
    """`Stereo3dFormat` members."""

    display_mode: str | msgspec.UnsetType = msgspec.UNSET
    anaglyph_type: str | msgspec.UnsetType = msgspec.UNSET
    interlace_type: str | msgspec.UnsetType = msgspec.UNSET
    use_interlace_swap: bool | msgspec.UnsetType = msgspec.UNSET
    use_sidebyside_crosseyed: bool | msgspec.UnsetType = msgspec.UNSET
    use_squeezed_frame: bool | msgspec.UnsetType = msgspec.UNSET


class OutputFormat(Settings, frozen=True, kw_only=True):
    """`ImageFormatSettings` members, the snapshot writer ordering governing members before those their writes reset."""

    media_type: str | msgspec.UnsetType = msgspec.UNSET
    file_format: str | msgspec.UnsetType = msgspec.UNSET
    color_mode: str | msgspec.UnsetType = msgspec.UNSET
    color_depth: str | msgspec.UnsetType = msgspec.UNSET
    quality: int | msgspec.UnsetType = msgspec.UNSET
    compression: int | msgspec.UnsetType = msgspec.UNSET
    use_preview: bool | msgspec.UnsetType = msgspec.UNSET
    exr_codec: str | msgspec.UnsetType = msgspec.UNSET
    use_exr_interleave: bool | msgspec.UnsetType = msgspec.UNSET
    use_jpeg2k_ycc: bool | msgspec.UnsetType = msgspec.UNSET
    use_jpeg2k_cinema_preset: bool | msgspec.UnsetType = msgspec.UNSET
    use_jpeg2k_cinema_48: bool | msgspec.UnsetType = msgspec.UNSET
    jpeg2k_codec: str | msgspec.UnsetType = msgspec.UNSET
    tiff_codec: str | msgspec.UnsetType = msgspec.UNSET
    use_cineon_log: bool | msgspec.UnsetType = msgspec.UNSET
    cineon_black: int | msgspec.UnsetType = msgspec.UNSET
    cineon_white: int | msgspec.UnsetType = msgspec.UNSET
    cineon_gamma: float | msgspec.UnsetType = msgspec.UNSET
    views_format: str | msgspec.UnsetType = msgspec.UNSET
    stereo_3d_format: Stereo3dFormat | msgspec.UnsetType = msgspec.UNSET
    color_management: str | msgspec.UnsetType = msgspec.UNSET
    view_settings: ViewSettings | msgspec.UnsetType = msgspec.UNSET
    display_settings: DisplaySettings | msgspec.UnsetType = msgspec.UNSET
    linear_colorspace_settings: Colorspace | msgspec.UnsetType = msgspec.UNSET

    @classmethod
    def exr(cls, output: Output, *, layered: bool) -> Outcome[Self]:
        """Returns the EXR an output class writes, half-float DWAB for beauty and full-float ZIP for data and mattes, refusing the preview class."""
        container = partial(cls, media_type="MULTI_LAYER_IMAGE", file_format="OPEN_EXR_MULTILAYER") if layered else partial(cls, media_type="IMAGE", file_format="OPEN_EXR")
        match output:
            case Output.BEAUTY:
                return Ok(container(color_depth="16", exr_codec="DWAB"))
            case Output.DATA | Output.MATTE:
                return Ok(container(color_depth="32", exr_codec="ZIP"))
            case Output.PREVIEW:
                return Error(Fault.of(Reason.OUTSIDE, "File Output class", output.name, member=", ".join(member.name for member in Output if member is not Output.PREVIEW)))

    @classmethod
    def stored(cls, settings: bpy.types.ImageFormatSettings) -> Self:
        """Reads every member image format settings hold."""
        return msgspec.convert(settings, cls, from_attributes=True)

    @property
    def layered(self) -> bool:
        """Whether the format writes one multilayer file."""
        return self.media_type == "MULTI_LAYER_IMAGE"

    def applied(self, settings: bpy.types.ImageFormatSettings) -> Outcome[None]:
        """Writes the set members onto image format settings."""
        return assigned(settings, member_paths(self.members()))

    @contextmanager
    def held(self, settings: bpy.types.ImageFormatSettings) -> Generator[Outcome[None]]:
        """Writes the format for the scope, the whole prior struct, pointer members included, restored on exit on every path."""
        with ExitStack() as restore:
            yield Snapshot.capture(settings, inactive=True).map(lambda prior: restore.callback(prior.apply, settings)).bind(lambda _: self.applied(settings))


class FileItem(Settings, frozen=True, kw_only=True):
    """`NodeCompositorFileOutputItem` members, `format` overriding the node's when `override_node_format` is set."""

    name: str
    socket_type: "rna_enums.NodeSocketDataTypeItems"
    vector_socket_dimensions: int | msgspec.UnsetType = msgspec.UNSET
    override_node_format: bool | msgspec.UnsetType = msgspec.UNSET
    save_as_render: bool | msgspec.UnsetType = msgspec.UNSET
    format: OutputFormat | msgspec.UnsetType = msgspec.UNSET


class FileItems(ItemContent, frozen=True, kw_only=True):
    """Semantic keys bound to native File Output items under their original requests."""

    # --- [STATE]

    items: Mapping[Key, FileItem]
    _key: ClassVar[Key] = "file_items"

    # --- [READS]

    @staticmethod
    def _bound(live: bpy.types.CompositorNodeOutputFile, identity: Identity) -> tuple[Mapping[str, tuple[Key, str, str]], dict[str, bpy.types.NodeCompositorFileOutputItem], bpy.types.NodeInputs]:
        """Returns the key, request, and stored name bound to each socket identifier, native items by socket identifier, and node inputs, raising `TypeError` for a record `write` never stored."""
        match live, converted_value(live.get(identity.identifier(FileItems._key), {}), Mapping[str, Mapping[str, str]], live):
            case bpy.types.CompositorNodeOutputFile(inputs=bpy.types.bpy_prop_collection() as inputs), Ok(bindings):
                return (
                    {row["identifier"]: (key, row["request"], row["name"]) for key, row in bindings.items()},
                    {socket.identifier: item for item, socket in zip(live.file_output_items, inputs)},
                    inputs,
                )
            case other:
                raise TypeError(other)

    @staticmethod
    def _members(item: FileItem) -> Mapping[RnaPath, Value]:
        return member_paths({path: value for path, value in item.members().items() if path != ("name",)})

    def _matched(self, bindings: Mapping[str, tuple[Key, str, str]], inventory: Iterable[str], /) -> tuple[str | None, ...]:
        return matched_items(((row[:2], identifier) for identifier in inventory if (row := bindings.get(identifier)) is not None), ((key, wanted.name) for key, wanted in self.items.items()))

    @staticmethod
    def held(live: bpy.types.CompositorNodeOutputFile, identity: Identity) -> Mapping[Key, bpy.types.NodeCompositorFileOutputItem]:
        """Returns bound native items, omitting items removed from the native collection."""
        bindings, inventory, _ = FileItems._bound(live, identity)
        return {key: inventory[identifier] for identifier, (key, _, _) in bindings.items() if identifier in inventory}

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        """Whether the File Output node holds these items in order with these members."""

        def matched(output: bpy.types.CompositorNodeOutputFile) -> bool:
            bindings, inventory, _ = self._bound(output, identity)
            return len(inventory) == len(self.items) and all(
                bindings.get(identifier) == (key, wanted.name, item.name) and not differing(item, self._members(wanted))
                for (identifier, item), (key, wanted) in zip(inventory.items(), self.items.items())
            )

        return _output(live).map(matched)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        """Returns semantic keys bound to current native socket identifiers."""
        match live:
            case bpy.types.CompositorNodeOutputFile() as output:
                bindings, inventory, _ = self._bound(output, identity)
                return {key: identifier for identifier, (key, _, _) in bindings.items() if identifier in inventory}
            case _:
                return dict[str, str]()

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        """Returns surviving native identifiers at their desired enabled positions."""
        match live:
            case bpy.types.CompositorNodeOutputFile() as output:
                bindings, inventory, inputs = self._bound(output, identity)
                matched = self._matched(bindings, inventory)
                outputs: bpy.types.NodeOutputs = output.outputs
                positions = (*matched, *(socket.identifier for socket in inputs if socket.identifier not in inventory and socket.enabled))
                return {
                    False: {index: identifier for index, identifier in enumerate(positions) if identifier is not None},
                    True: {index: socket.identifier for index, socket in enumerate(socket for socket in outputs if socket.enabled)},
                }
            case _:
                return {False: dict[int, str](), True: dict[int, str]()}

    # --- [WRITES]

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        """Keeps native identifiers for unchanged requests and creates changed requests once."""

        def written(output: bpy.types.CompositorNodeOutputFile) -> Outcome[None]:
            bindings, inventory, inputs = self._bound(output, identity)
            matched = self._matched(bindings, inventory)
            names = {identifier: inventory[identifier].name for identifier in matched if identifier is not None}
            items = output.file_output_items
            answers: list[Outcome[None]] = []

            def reconciled(key: Key, wanted: FileItem, retained: str | None) -> tuple[Key, dict[str, str]]:
                match retained:
                    case None:
                        item = items.new(wanted.socket_type, wanted.name)
                        identifier = inputs[len(items) - 1].identifier
                    case identifier:
                        item = items[names[identifier]]
                        match bindings[identifier]:
                            case previous if previous != (key, wanted.name, item.name):
                                item.name = wanted.name
                            case _:
                                pass
                bound = {"request": wanted.name, "identifier": identifier, "name": item.name}
                answers.append(assigned(item, self._members(wanted)))
                return key, bound

            def committed() -> None:
                removed = tuple(index for index, identifier in enumerate(inventory) if identifier not in names)
                seq.iter(lambda index: items.remove(items[index]))(reversed(removed))
                kept = dict(reconciled(key, wanted, retained) for (key, wanted), retained in zip(self.items.items(), matched))
                desired = tuple(row["identifier"] for row in kept.values())
                ordered_items(dict.fromkeys((*(identifier for identifier in inventory if identifier in names), *desired)), desired, items.move)
                output[identity.identifier(self._key)] = kept

            committed_items = catch(catch(catch(catch(committed, exception=KeyError), exception=RuntimeError), exception=TypeError), exception=ValueError)()
            return accumulated((*answers, committed_items.map_error(partial(Fault.of, Refusal.REFUSED, output)))).map(lambda _: None)

        return _output(live).bind(written)


# --- [OPERATIONS] -----------------------------------------------------------------------


def format_member(struct: type[Struct]) -> Option[str]:
    """Returns the member holding the struct's image format, Nothing for a struct holding none."""
    return option.of_optional(
        next((prop.identifier for prop in struct.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and prop.fixed_type == rna_definition(bpy.types.ImageFormatSettings)), None)
    )


def storage_depth(settings: bpy.types.ImageFormatSettings) -> Option[Depth]:
    """Returns the depth storing the format's bits, the float type of a linear format and else the integer one, Nothing for packed 10-bit and 12-bit files."""
    return option.of_optional(min((depth for depth in Depth if depth.bits == int(settings.color_depth)), key=lambda depth: -depth if settings.has_linear_colorspace else depth, default=None))


def code_step(settings: bpy.types.ImageFormatSettings) -> float:
    """Returns the value between adjacent integer codes the format stores, 0 for a linear format, which stores floats."""
    return 0.0 if settings.has_linear_colorspace else 1.0 / ((1 << int(settings.color_depth)) - 1)


def rounds_straight(settings: bpy.types.ImageFormatSettings) -> bool:
    """Whether the writer rounds straight color, as every integer format holding alpha does but 16-bit TIFF, which stores associated alpha."""
    return not settings.has_linear_colorspace and settings.color_mode == "RGBA" and not (settings.file_format == "TIFF" and settings.color_depth == "16")


def extension(settings: bpy.types.ImageFormatSettings) -> Option[str]:
    """Returns the still suffix the host's name of a format states, `.j2c` for a JPEG2000 codestream, Nothing for a movie format."""
    return option.of_optional(".j2c" if (settings.file_format, settings.jpeg2k_codec) == ("JPEG2000", "J2K") else _EXTENSIONS.get(settings.file_format))


def image_formats(scene: bpy.types.Scene) -> tuple[bpy.types.ImageFormatSettings, ...]:
    """Returns scene, nested File Output, and overriding item formats once per tree."""
    nodes = tuple(
        node
        for tree in nested(effect.node_group for effect in scene.compositor_effects if isinstance(effect.node_group, bpy.types.CompositorNodeTree))
        for node in tree.nodes
        if isinstance(node, bpy.types.CompositorNodeOutputFile)
    )
    return (scene.render.image_settings, *(node.format for node in nodes), *(item.format for node in nodes for item in node.file_output_items if item.override_node_format))


def _captured(context: bpy.types.Context) -> Outcome[Snapshot]:
    """Context scene's output format settings."""
    return rooted(bpy.types.Scene, context).bind(lambda scene: Snapshot.capture(scene.render.image_settings))


def _output(live: bpy.types.Node) -> Outcome[bpy.types.CompositorNodeOutputFile]:
    """Node as File Output, else `absent` fault naming its items."""
    return option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="file_output_items"))


# --- [COMPOSITION] ----------------------------------------------------------------------

format_listing: Final = Listing(
    preset=Preset(key="image_formats", decoder=SNAPSHOT_DECODER),
    current=_captured,
    matches=lambda context, values: _captured(context).map(lambda held: tuple(not transfer(held.tree, value.tree) for value in values)),
    applied=lambda context, value: rooted(bpy.types.Scene, context).bind(lambda scene: answered(value.apply(scene.render.image_settings), "Output format holds preset")),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "EXR",
    "Colorspace",
    "FileItem",
    "FileItems",
    "OutputFormat",
    "Stereo3dFormat",
    "code_step",
    "extension",
    "format_listing",
    "format_member",
    "image_formats",
    "rounds_straight",
    "storage_depth",
]
