"""Stand a Preview Surface in for a MaterialX document, for programs that read no other shading of a USD stage."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from importlib import import_module
from itertools import count
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
from MaterialX.PyMaterialXCore import Document, Node, PortElement
from msgspec import Struct
import numpy
from numpy.typing import NDArray

from rasm.materials.interchange.fields import (
    componentwise,
    constant_field,
    Coordinates,
    expression,
    Field,
    field_textures,
    float_values,
    graph_fields,
    ImageAsset,
    mix,
    normalized,
    Sample,
    selected_channels,
    Texture,
)
from rasm.materials.interchange.meshes import BoundMeshes
from rasm.materials.interchange.rasters import field_rasterizer, PREVIEW_ENCODINGS
from rasm.rasters.color.processors import REC709_SCENE
from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.surfaces import OPENPBR

gf, sdf, sdr, shade, usd = map(import_module, ("pxr.Gf", "pxr.Sdf", "pxr.Sdr", "pxr.UsdShade", "pxr.Usd"))

# --- [VALUES] ---------------------------------------------------------------------------

_PREVIEW: Final = "UsdPreviewSurface"

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewFields(Struct, frozen=True):
    """Preview Surface inputs standing for a closure.

    Attributes:
        values: Field of each input by name.
        unsupported: Parts of the closure Preview Surface has no counterpart for.
        approximated: Parts it reproduces approximately.
        failed: Inputs left out, each with its reason.
    """

    values: Mapping[str, Field] = MappingProxyType({})
    unsupported: tuple[str, ...] = ()
    approximated: tuple[str, ...] = ()
    failed: tuple[Fault, ...] = ()


class TextureNode(Struct, frozen=True):
    """Texture shader several Preview Surface inputs read.

    Attributes:
        adjustments: Scale and bias of each channel in use.
        links: Shader output each Preview Surface input reads.
    """

    adjustments: Mapping[int, tuple[float, float]] = MappingProxyType({})
    links: Mapping[str, str] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REFLECTANCE]


def fresnel(ior: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Calculates dielectric reflectance at normal incidence."""
    return numpy.asarray(numpy.square((ior - 1.0) / (ior + 1.0)), dtype=numpy.float32)


def conductor_reflectance(ior: NDArray[numpy.float32], extinction: NDArray[numpy.float32], /) -> object:
    """Calculates conductor reflectance at normal incidence from its index and extinction."""
    absorbed = numpy.square(extinction)
    return (numpy.square(ior - 1.0) + absorbed) / (numpy.square(ior + 1.0) + absorbed)


def spread(roughness: NDArray[numpy.float32], coat: NDArray[numpy.float32], weight: NDArray[numpy.float32], /) -> object:
    """Widens a highlight by the coat above it, as OpenPBR does."""
    return mix(numpy.minimum(1.0, roughness**4 + 2.0 * coat**4) ** 0.25, roughness, weight)


def coated(color: NDArray[numpy.float32], tint: NDArray[numpy.float32], ior: NDArray[numpy.float32], darkening: NDArray[numpy.float32], weight: NDArray[numpy.float32], /) -> object:
    """Tints a base by the coat above it, and darkens it by the light the coat keeps inside, as OpenPBR's reference graph does."""
    kept = 1.0 - (1.0 - fresnel(ior)) / numpy.square(ior)
    return color * mix(tint, numpy.ones_like(tint), weight) * mix((1.0 - kept) / (1.0 - color * kept), numpy.ones_like(color), weight * darkening)


def relative_ior(ior: NDArray[numpy.float32], coat: NDArray[numpy.float32], weight: NDArray[numpy.float32], level: NDArray[numpy.float32], /) -> object:
    """Reflectance head-on of a base under a coat, by the ratio of both indices and the weight of the highlight."""
    ratio = numpy.maximum(ior / coat, coat / ior)
    return numpy.clip(level * fresnel(mix(ratio, ior, weight)), 0.0, 1.0)


def visible_share(opacity: NDArray[numpy.float32], weight: NDArray[numpy.float32], total: NDArray[numpy.float32], /) -> object:
    """Calculates the part one side of a mix holds of the total opacity."""
    return numpy.divide(opacity * weight, total, out=numpy.zeros_like(total), where=total > 0.0)


def specular_lobes(values: Mapping[str, Field], dielectric: Field, /) -> dict[str, Field]:
    """Moves a metallic workflow to diffuse and specular colors over a dielectric reflectance."""
    color, metalness = values.get("diffuseColor", (0.18, 0.18, 0.18)), values.get("metallic", 0.0)
    return {name: value for name, value in values.items() if name != "metallic"} | {
        "diffuseColor": componentwise(numpy.multiply, color, componentwise(numpy.subtract, 1.0, metalness)),
        "specularColor": expression(mix, color, dielectric, metalness),
        "useSpecularWorkflow": 1.0,
    }


# --- [CLOSURES]


def usual(name: str, /) -> Field:
    """Value a Preview Surface input has when nothing states it."""
    return constant_field(_definition().GetShaderInput(name).GetDefaultValue())


@cache
def _definition() -> object:
    return sdr.Registry().GetShaderNodeByIdentifier(_PREVIEW)


def evaluated[T](name: str, calculate: Callable[[], T], /) -> Outcome[T]:
    """Runs the calculation of one input, describing a failure by the input's name."""
    try:
        return Ok(calculate())
    except (ValueError, ArithmeticError, KeyError, TypeError) as cause:
        return Error(Fault.of(Reason.FAILED, name, ". ".join(map(str, cause.args))))


def previewed(document: Document, read: Callable[[PortElement], object], /) -> Callable[[str], PreviewFields]:
    """Returns the projection of a shading node by its name, each done once."""

    def field(node: Node, name: str, /) -> Field:
        port = node.getActiveInput(name) or node.getNodeDef().getActiveInput(name)
        match read(port):
            case str() | ImageAsset():
                raise MaterialXError(node.getNamePath(), name, "expected a number")
            case value:
                return value

    def linked(node: Node, name: str, /) -> Node | None:
        port = node.getInput(name)
        return port.getConnectedNode() if port is not None else None

    def rows(stated: Mapping[str, Callable[[], Field]], /, *, unsupported: tuple[str, ...] = (), approximated: tuple[str, ...] = ()) -> PreviewFields:
        results = {name: evaluated(name, calculate) for name, calculate in stated.items()}
        values = {name: result.ok for name, result in results.items() if isinstance(result, Ok)}
        return PreviewFields(values, unsupported, approximated, tuple(fault for result in results.values() if isinstance(result, Error) for fault in result.error))

    def normal(node: Node, /) -> dict[str, Callable[[], Field]]:
        return {"normal": partial(field, node, "normal")} if linked(node, "normal") is not None else {}

    def open_pbr(node: Node, /) -> PreviewFields:
        get = partial(field, node)

        def used(name: str, /) -> bool:
            return linked(node, name) is not None or get(name) != 0.0

        def changed(name: str, value: Field, /) -> bool:
            return linked(node, name) is not None or get(name) != value

        base = partial(componentwise, numpy.multiply)
        coat, tinted = used("coat_weight"), changed("specular_color", (1.0, 1.0, 1.0)) or changed("specular_weight", 1.0)
        plain = {"diffuseColor": lambda: base(get("base_color"), get("base_weight")), "roughness": lambda: get("specular_roughness")}
        covered = {
            "diffuseColor": lambda: expression(coated, plain["diffuseColor"](), *map(get, ("coat_color", "coat_ior", "coat_darkening", "coat_weight"))),
            "roughness": lambda: expression(spread, *map(get, ("specular_roughness", "coat_roughness", "coat_weight"))),
            "clearcoat": lambda: get("coat_weight"),
            "clearcoatRoughness": lambda: get("coat_roughness"),
        }
        shared = {
            "metallic": lambda: get("base_metalness"),
            "opacity": lambda: get("geometry_opacity"),
            "ior": lambda: get("coat_ior" if coat else "specular_ior"),
            **({"normal": lambda: get("geometry_normal")} if linked(node, "geometry_normal") is not None else {}),
            **({"emissiveColor": lambda: base(get("emission_color"), get("emission_luminance"))} if used("emission_luminance") else {}),
        }
        held = rows({**plain, **(covered if coat else {}), **shared})
        lobes = {"transmission": "the light that passes through it", "subsurface": "the light that scatters below its surface", "fuzz": "its fuzz", "thin_film": "the colors of its film"}
        missing = tuple(text for lobe, text in lobes.items() if used(f"{lobe}_weight"))
        stretched = ("the stretch of its highlight",) if used("specular_roughness_anisotropy") or (coat and used("coat_roughness_anisotropy")) else ()
        own = ("the relief of its coat",) if coat and linked(node, "geometry_coat_normal") is not None and linked(node, "geometry_coat_normal") != linked(node, "geometry_normal") else ()
        rough = ("the roughness of its body",) if used("base_diffuse_roughness") else ()
        near = (*(("the base under its coat",) if coat else ()), *(("how bright its light is",) if "emissiveColor" in shared else ()))
        if not (coat or tinted) or not {"diffuseColor", "metallic"} <= held.values.keys():
            return PreviewFields(held.values, (*missing, *stretched, *own, *rough), near, held.failed)
        facing = expression(relative_ior, *map(get, ("specular_ior", "coat_ior", "coat_weight", "specular_weight")))
        return PreviewFields(specular_lobes(held.values, componentwise(numpy.multiply, get("specular_color"), facing)), (*missing, *stretched, *own, *rough), near, held.failed)

    def roughness(node: Node, /) -> Field:
        """Reads the roughness behind both widths of a highlight."""
        return expression(lambda widths: numpy.clip(numpy.prod(widths, axis=-1, keepdims=True), 0.0, 1.0) ** 0.25, field(node, "roughness"))

    def scattered(node: Node, /) -> PreviewFields:
        """Projects a lobe onto the matte or the metallic body of Preview Surface."""
        get, category = partial(field, node), node.getCategory()
        dull = {"metallic": lambda: 0.0, "ior": lambda: 1.0, "roughness": lambda: 1.0, **normal(node)}
        shiny = {"metallic": lambda: 1.0, "roughness": lambda: roughness(node), **normal(node)}
        match category:
            case "oren_nayar_diffuse_bsdf":
                return rows({"diffuseColor": lambda: get("color"), **dull})
            case "translucent_bsdf" | "subsurface_bsdf" | "sheen_bsdf":
                return rows({"diffuseColor": lambda: get("color"), **dull}, approximated=(f"its {category.removesuffix('_bsdf')} light",))
            case "generalized_schlick_bsdf":
                return rows({"diffuseColor": lambda: get("color0"), **shiny})
            case "conductor_bsdf":
                return rows({"diffuseColor": lambda: expression(conductor_reflectance, get("ior"), get("extinction")), **shiny}, approximated=("the edge of its metal",))
            case "dielectric_bsdf":
                return rows(
                    node,
                    {"diffuseColor": lambda: get("tint"), "metallic": lambda: 0.0, "ior": lambda: get("ior"), "roughness": lambda: roughness(node), **normal(node)},
                    unsupported=("the light that passes through it",),
                )
            case _:
                raise MaterialXError(node.getNamePath(), "Preview Surface has no counterpart", category)

    @cache
    def seen(name: str, /) -> PreviewFields:
        node = document.getNode(name)
        match node.getCategory():
            case category if category == OPENPBR:
                return open_pbr(node)
            case "mix":
                front, back = (seen(side.getName()) for port in ("fg", "bg") if (side := linked(node, port)) is not None)
                return area_mix(front, back, field(node, "mix"))
            case "surface":
                body, light = linked(node, "bsdf"), linked(node, "edf")
                held = seen(body.getName()) if body is not None else PreviewFields({"diffuseColor": (0.0, 0.0, 0.0), "ior": 1.0, "roughness": 1.0})
                glow = {"emissiveColor": field(light, "color")} if light is not None and light.getCategory() == "uniform_edf" else {}
                near = (*held.approximated, *(("how bright its light is",) if light is not None else ()))
                return PreviewFields({**held.values, **glow, "opacity": field(node, "opacity")}, held.unsupported, near, held.failed)
            case "surface_unlit":
                share, opacity = field(node, "transmission"), field(node, "opacity")
                clear = componentwise(numpy.subtract, 1.0, share)
                light = componentwise(numpy.multiply, componentwise(numpy.multiply, field(node, "emission_color"), field(node, "emission")), clear)
                values = {"diffuseColor": (0.0, 0.0, 0.0), "ior": 1.0, "roughness": 1.0, "emissiveColor": light, "opacity": componentwise(numpy.multiply, opacity, clear)}
                return PreviewFields(values, approximated=("how bright its light is",))
            case _:
                return scattered(node)

    return seen


def area_mix(front: PreviewFields, back: PreviewFields, weight: Field, /) -> PreviewFields:
    """Blend the two closures in proportion to their visible areas."""

    def lobes(values: Mapping[str, Field], /) -> Mapping[str, Field]:
        return values if "specularColor" in values else specular_lobes(values, expression(fresnel, values.get("ior", 1.5)))

    over, under = lobes(front.values), lobes(back.values)
    opacity, backing = over.get("opacity", 1.0), under.get("opacity", 1.0)
    total = expression(mix, opacity, backing, weight)
    share = weight if opacity == backing else expression(visible_share, opacity, weight, total)

    def blended(name: str, /) -> Field:
        default = usual(name)
        left, right = over.get(name, default), under.get(name, default)
        if left == right:
            return left
        result = expression(mix, left, right, share)
        return expression(normalized, result) if name == "normal" else result

    values = {name: blended(name) for name in over.keys() | under.keys() if name not in {"metallic", "useSpecularWorkflow", "opacity"}}
    return PreviewFields(
        values | {"opacity": total, "useSpecularWorkflow": 1.0}, (*back.unsupported, *front.unsupported), (*back.approximated, *front.approximated, "closureAreaMix"), (*back.failed, *front.failed)
    )


# --- [NETWORKS]


def author_preview(prim: object, document: Document, meshes: BoundMeshes, /) -> tuple[Fault, ...]:
    """Authors a Preview Surface under a material prim in place of the one Blender wrote, images it needs beside the stage.

    Returns:
        What Preview Surface left out or shows only approximately.
    """
    worn = document.getMaterialNodes()[0]
    stage, name = usd.Prim.GetStage(prim), f"The Preview Surface of {usd.Prim.GetName(prim)}"
    read = graph_fields(document, meshes.names, meshes.primary)
    seen, reduced = previewed(document, read), partial(_reduced, field_rasterizer(stage), cache(meshes.unit_square))

    def stated(fields: PreviewFields, /) -> tuple[Mapping[str, Field], tuple[Fault, ...]]:
        results = {key: evaluated(key, partial(reduced, key, value)) for key, value in fields.values.items()}
        values = {key: result.ok for key, result in results.items() if isinstance(result, Ok)}
        sampled = tuple(key for key, value in values.items() if isinstance(value, Sample) and all(value.texture.asset != image.asset for image in field_textures(fields.values[key])))
        failed = (*fields.failed, *(fault for result in results.values() if isinstance(result, Error) for fault in result.error))
        losses = (
            *(fault for member in dict.fromkeys(fields.unsupported) for fault in Fault.of(TextureReason.OMITTED, name, member=member)),
            *(fault for member in dict.fromkeys(fields.approximated) for fault in Fault.of(TextureReason.APPROXIMATED, name, member=member)),
            *(fault for member in sampled for fault in Fault.of(TextureReason.BAKED, name, member=member)),
            *(fault for held in failed for fault in Fault.of(TextureReason.OMITTED, name, held.cause, member=held.subject)),
        )
        return values, losses

    def moved(node: Node, /) -> PreviewFields:
        height, scale = (read(node.getActiveInput(key) or node.getNodeDef().getActiveInput(key)) for key in ("displacement", "scale"))
        out = selected_channels(height, (2,)) if node.getInput("displacement") is not None and node.getInput("displacement").getType() == "vector3" else height
        sideways = ("how it moves sideways",) if out is not height else ()
        return PreviewFields({"displacement": componentwise(numpy.multiply, componentwise(numpy.multiply, out, scale), meshes.world_scale())}, approximated=sideways)

    match evaluated("surface", lambda: seen(node.getName()) if (node := worn.getConnectedNode("surfaceshader")) is not None else PreviewFields()):
        case Ok(ok=surface):
            values, losses = stated(surface)
        case Error(faults):
            return tuple(loss for fault in faults for loss in Fault.of(TextureReason.OMITTED, name, fault.cause, member="all of it"))
    if (relief := worn.getConnectedNode("displacementshader")) is not None:
        match evaluated("displacement", partial(moved, relief)).map(stated):
            case Ok(ok=(height, told)):
                values, losses = {**values, **height}, (*losses, *told)
            case Error(faults):
                losses = (*losses, *(loss for fault in faults for loss in Fault.of(TextureReason.OMITTED, name, fault.cause, member="its displacement")))
    _connected(prim, values, meshes)
    return losses


def _reduced(rasterize: Callable[..., Field], domain: Callable[[str], Coordinates], name: str, field: Field, /) -> Field:
    """Turns a field into a constant or one texture sample."""
    prop = _definition().GetShaderInput(name)
    kind = prop.GetTypeAsSdfType().GetSdfType()
    return rasterize(field, 3 if name == "normal" or kind == sdf.ValueTypeNames.Color3f else 1, domain, color=kind == sdf.ValueTypeNames.Color3f)


def _connected(prim: object, values: Mapping[str, Field], meshes: BoundMeshes, /) -> None:
    """Writes the shaders of a Preview Surface and connects them to the outputs every program reads."""
    stage, material = usd.Prim.GetStage(prim), shade.Material(prim)
    free = (path for index in count() for path in (usd.Prim.GetPath(prim).AppendChild(f"Preview_{index}" if index else "Preview"),))
    folder = next(path for path in free if not stage.GetPrimAtPath(path))
    shade.NodeGraph.Define(stage, folder)
    types = sdf.ValueTypeNames

    def shader(identifier: str, stem: str, /, **inputs: tuple[object, object]) -> object:
        names = (path for index in count() for path in (folder.AppendChild(f"{stem}_{index}" if index else stem),))
        built = shade.Shader.Define(stage, next(path for path in names if not stage.GetPrimAtPath(path)))
        built.CreateIdAttr(identifier)
        for name, (kind, value) in inputs.items():
            port = built.CreateInput(name, kind)
            port.ConnectToSource(value) if isinstance(value, shade.Output) else port.Set(value)
        return built

    @cache
    def chart_reader(chart: str, /) -> object:
        return shader("UsdPrimvarReader_float2", "chart", varname=(types.String, chart)).CreateOutput("result", types.Float2)

    @cache
    def placed(coordinates: Coordinates, /) -> object:
        match coordinates.scale_rotation():
            case _ if coordinates == Coordinates(coordinates.chart):
                return chart_reader(coordinates.chart)
            case (x, y, angle):
                turn = {"scale": (types.Float2, gf.Vec2f(x, y)), "rotation": (types.Float, angle), "translation": (types.Float2, gf.Vec2f(*coordinates.offset))}
                return shader("UsdTransform2d", "placement", **{"in": (types.Float2, chart_reader(coordinates.chart))}, **turn).CreateOutput("result", types.Float2)
            case _:
                return chart_reader(meshes.author_chart(coordinates))

    def texture(image: Texture, adjustments: Mapping[int, tuple[float, float]], /) -> object:
        scale, bias = zip(*(adjustments.get(channel, (1.0, 0.0)) for channel in range(4)), strict=True)
        built = shader(
            "UsdUVTexture",
            "image",
            file=(types.Asset, sdf.AssetPath(image.asset)),
            sourceColorSpace=(types.Token, PREVIEW_ENCODINGS.get(image.source_space, "auto")),
            wrapS=(types.Token, image.wrap[0]),
            wrapT=(types.Token, image.wrap[1]),
            st=(types.Float2, placed(image.coordinates)),
            fallback=(types.Float4, gf.Vec4f(*image.fallback)),
            scale=(types.Float4, gf.Vec4f(*map(float, scale))),
            bias=(types.Float4, gf.Vec4f(*map(float, bias))),
        )
        if image.source_space:
            built.GetInput("file").GetAttr().SetColorSpace(image.source_space)
        return built

    samples = tuple((name, value) for name, value in values.items() if isinstance(value, Sample))
    outputs = {
        name: held.GetOutput(output) or held.CreateOutput(output, types.Float3 if output == "rgb" else types.Float)
        for image in dict.fromkeys(sample.texture for _, sample in samples)
        for node in texture_nodes(tuple((name, sample) for name, sample in samples if sample.texture == image))
        for held in (texture(image, node.adjustments),)
        for name, output in node.links.items()
    }

    def native(name: str, value: Field, /) -> object:
        kind = _definition().GetShaderInput(name).GetTypeAsSdfType().GetSdfType()
        numbers = float_values(value)
        return kind, gf.Vec3f(*numbers) if len(numbers) == 3 else int(numbers[0]) if kind == types.Int else numbers[0]

    constants = {name: native(name, value) for name, value in values.items() if not isinstance(value, Sample) and value != usual(name)}
    linked = {name: (_definition().GetShaderInput(name).GetTypeAsSdfType().GetSdfType(), output) for name, output in outputs.items()}
    presence = {"opacityMode": (types.Token, "presence")} if "opacity" in constants.keys() | linked.keys() and _definition().GetShaderInput("opacityMode") else {}
    surface = shader(_PREVIEW, "surface", **constants, **linked, **presence)
    for name, (kind, _) in constants.items():
        if kind == types.Color3f:
            surface.GetInput(name).GetAttr().SetColorSpace(REC709_SCENE)
    if "normal" in values and meshes.primary:
        material.CreateInput("frame:stPrimvarName", types.String).Set(meshes.primary)
    material.CreateSurfaceOutput().ConnectToSource(surface.CreateOutput("surface", types.Token))
    if "displacement" in values:
        material.CreateDisplacementOutput().ConnectToSource(surface.CreateOutput("displacement", types.Token))


def texture_nodes(samples: tuple[tuple[str, Sample], ...], /) -> tuple[TextureNode, ...]:
    """Shares a texture shader among the inputs reading one image whose channels agree on scale and bias."""

    def placed(nodes: tuple[TextureNode, ...], row: tuple[str, Sample], /) -> tuple[TextureNode, ...]:
        name, sample = row
        used = dict(zip(sample.components, zip(*sample.coefficients(), strict=True), strict=True))
        output = "rgb" if len(sample.components) == 3 else "rgba"[sample.components[0]]
        index = next((index for index, node in enumerate(nodes) if all(node.adjustments.get(channel, pair) == pair for channel, pair in used.items())), len(nodes))
        (node,) = nodes[index : index + 1] or (TextureNode(),)
        return (*nodes[:index], TextureNode({**node.adjustments, **used}, {**node.links, name: output}), *nodes[index + 1 :])

    return reduce(placed, samples, ())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
