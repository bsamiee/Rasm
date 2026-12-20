"""Project material closures onto Preview Surface inputs and author its shader network."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from types import MappingProxyType

from expression import Error, Ok
from msgspec import Struct
import numpy
from numpy.typing import NDArray

from rasm.materials.exchange.bindings import COLORS, gf, sdf, sdr, shade, TYPES
from rasm.materials.exchange.exports.fields import clip, componentwise, constant_field, Coordinates, expression, Field, mix, normalized, Sample, Texture
from rasm.materials.exchange.exports.meshes import BoundMeshes
from rasm.materials.exchange.exports.networks import connect, property_type, ShaderNetwork, supply
from rasm.materials.exchange.exports.rasters import PREVIEW_ENCODINGS
from rasm.materials.exchange.exports.sampling import linear_color
from rasm.materials.exchange.usd_shaders import color_space, input_value
from rasm.rasters.color.processors import REC709_SCENE
from rasm.records.faults import Fault, Outcome, Reason

# --- [MODELS] -------------------------------------------------------------------------------


class PreviewFields(Struct, frozen=True):
    """Preview Surface inputs standing for a closure.

    Attributes:
        values: Field of each input by name.
        unsupported: Closure inputs Preview Surface has no counterpart for.
        approximated: Closure inputs and lobes it reproduces approximately.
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


# --- [OPERATIONS] ---------------------------------------------------------------------------


def evaluated[T](name: str, calculate: Callable[[], T], /) -> Outcome[T]:
    """Runs the calculation of one input, describing a failure by the input's name."""
    try:
        return Ok(calculate())
    except (ValueError, ArithmeticError, KeyError, TypeError) as cause:
        return Error(Fault.of(Reason.FAILED, name, cause))


# --- [REFLECTANCE]


def fresnel(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    """Calculates dielectric reflectance at normal incidence."""
    (ior,) = operands
    return numpy.asarray(numpy.square((ior - 1.0) / (ior + 1.0)), dtype=numpy.float32)


def conductor_reflectance(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    """Calculates conductor reflectance at normal incidence from its index and extinction."""
    ior, extinction = operands
    absorbed = numpy.square(extinction)
    return (numpy.square(ior - 1.0) + absorbed) / (numpy.square(ior + 1.0) + absorbed)


def coat_gain(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    """Scales a coat weight so a clearcoat of the substrate's index reflects as much as the coat."""
    weight, substrate, coat = operands
    reflected, response = weight * fresnel((coat,)), fresnel((substrate,))
    return numpy.clip(numpy.divide(reflected, response, out=(reflected > 0.0).astype(numpy.float32), where=response > 0.0), 0.0, 1.0)


def visible_share(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    """Calculates the part one side of a mix holds of the total opacity."""
    opacity, weight, total = operands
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


def open_pbr_preview(shader: object, definition: object, sample: Callable[[object], Field], /) -> PreviewFields:
    """Project the composed OpenPBR lobes onto Preview Surface inputs."""
    properties = {name: sdr.ShaderNode.GetShaderInput(definition, name) for name in sdr.ShaderNode.GetShaderInputNames(definition)}
    inputs = {name: input_value(shader, definition, name) for name in properties}
    linked = frozenset(name for name, (_, attr) in inputs.items() if attr is not None and shade.Output(attr))

    @cache
    def read(name: str, /) -> Field:
        value, attr = inputs[name]
        if name in linked:
            return sample(attr)
        managed = property_type(properties[name]) in COLORS
        return constant_field(linear_color(value, color_space(attr) if attr is not None else "") if managed else value)

    def active(name: str, /) -> bool:
        return name in linked or bool(inputs[name][0])

    def changed(name: str, /) -> bool:
        return name in linked or inputs[name][0] != (0.0 if name == "coat_darkening" else properties[name].GetDefaultValue())

    coat = active("coat_weight")
    tint = tuple(filter(changed, ("specular_color", "specular_weight")))
    fitted = bool(tint) or (coat and (changed("coat_ior") or changed("specular_ior")))
    index = "coat_ior" if coat and fitted else "specular_ior"
    coat_normal = coat and changed("geometry_coat_normal")
    normals = ("geometry_normal",) if changed("geometry_normal") else ("geometry_coat_normal",) if coat_normal else ()
    sources = {
        "diffuseColor": ("base_color", "base_weight"),
        "metallic": ("base_metalness",),
        "roughness": ("specular_roughness",),
        "opacity": ("geometry_opacity",),
        "ior": (index,),
        **({"normal": normals} if normals else {}),
        **({"emissiveColor": ("emission_color", "emission_luminance")} if active("emission_luminance") else {}),
        **({"clearcoatRoughness": ("coat_roughness",)} if coat else {}),
    }

    def product(names: tuple[str, ...], /) -> Field:
        return reduce(partial(componentwise, numpy.multiply), map(read, names))

    def clearcoat() -> Field:
        return read("coat_weight") if index == "coat_ior" else expression(coat_gain, *map(read, ("coat_weight", index, "coat_ior")))

    results = {name: evaluated(name, partial(product, names)) for name, names in sources.items()} | ({"clearcoat": evaluated("clearcoat", clearcoat)} if coat else {})
    fields: Mapping[str, Field] = {name: result.ok for name, result in results.items() if isinstance(result, Ok)}
    tinted: Outcome[Mapping[str, Field]] = (
        evaluated("specularColor", lambda: specular_lobes(fields, componentwise(numpy.multiply, product(("specular_color", "specular_weight")), expression(fresnel, read("specular_ior")))))
        if fitted and {"diffuseColor", "metallic"} <= fields.keys()
        else Ok(fields)
    )
    values = tinted.default_value(fields)
    consumed = {*(name for names in sources.values() for name in names), "coat_weight", "coat_ior", "specular_ior", *(tint if "specularColor" in values else ())}
    inactive = tuple(f"{name.removesuffix('_weight')}_" for name in inputs if name.endswith("_weight") and not active(name))
    return PreviewFields(
        values,
        unsupported=tuple(
            name
            for name in inputs
            if name not in consumed
            and changed(name)
            and not name.removeprefix("geometry_").startswith(inactive)
            and (name != "geometry_coat_normal" or (coat_normal and inputs[name] != inputs["geometry_normal"]))
        ),
        approximated=(*((*tint, *(("sharedCoatIor",) if coat else ())) if "specularColor" in values else ()), *(name for name in normals if name == "geometry_coat_normal")),
        failed=tuple(fault for result in (*results.values(), tinted) if isinstance(result, Error) for fault in result.error),
    )


def conductor_preview(ior: Field, extinction: Field, roughness: Field, normal: Field | None, /, *, approximated: tuple[str, ...]) -> PreviewFields:
    """Stands a metal of the conductor's reflectance at normal incidence in for a physical conductor."""
    values: dict[str, Field] = {"diffuseColor": expression(conductor_reflectance, ior, extinction), "roughness": expression(clip, roughness, 0.0, 1.0), "metallic": 1.0}
    return PreviewFields(values if normal is None else values | {"normal": normal}, approximated=("conductorFresnel", *approximated))


def area_mix(front: PreviewFields, back: PreviewFields, weight: Field, definition: object, /) -> PreviewFields:
    """Blend the two closures in proportion to their visible areas."""

    def lobes(values: Mapping[str, Field], /) -> Mapping[str, Field]:
        return values if "specularColor" in values else specular_lobes(values, expression(fresnel, values.get("ior", 1.5)))

    over, under = lobes(front.values), lobes(back.values)
    opacity, backing = over.get("opacity", 1.0), under.get("opacity", 1.0)
    total = expression(mix, opacity, backing, weight)
    share = weight if opacity == backing else expression(visible_share, opacity, weight, total)

    def blended(name: str, /) -> Field:
        default = constant_field(sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue())
        left, right = over.get(name, default), under.get(name, default)
        if left == right:
            return left
        result = expression(mix, left, right, share)
        return expression(lambda operands: normalized(operands[0]), result) if name == "normal" else result

    values = {name: blended(name) for name in over.keys() | under.keys() if name not in {"metallic", "useSpecularWorkflow", "opacity"}}
    return PreviewFields(
        values | {"opacity": total, "useSpecularWorkflow": 1.0}, (*back.unsupported, *front.unsupported), (*back.approximated, *front.approximated, "closureAreaMix"), (*back.failed, *front.failed)
    )


# --- [NETWORK]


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


def author_preview(network: ShaderNetwork, values: Mapping[str, object], meshes: BoundMeshes, /, *, terminal: object | None = None) -> None:
    """Authors Preview Surface beneath a material and connects its universal terminals.

    Args:
        network: Network of the material prim.
        values: Constant or texture sample of each input.
        meshes: Meshes bound to the material, which receive a primvar for each sheared UV placement.
        terminal: Existing Preview Surface to update, absent to define a new one.
    """
    material, identifier = shade.Material(network.owner), "UsdPreviewSurface"
    definition = network.definition(identifier)

    @cache
    def chart_reader(chart: str, /) -> object:
        return network.output(network.shader("UsdPrimvarReader_float2", varname=chart), "result")

    @cache
    def placed(coordinates: Coordinates, /) -> object:
        match coordinates.scale_rotation():
            case _ if coordinates == Coordinates(coordinates.chart):
                return chart_reader(coordinates.chart)
            case (x, y, angle):
                transform = {"in": chart_reader(coordinates.chart), "scale": gf.Vec2f(x, y), "rotation": angle, "translation": gf.Vec2f(*coordinates.offset)}
                return network.output(network.shader("UsdTransform2d", **transform), "result")
            case _:
                return chart_reader(meshes.author_chart(coordinates))

    def texture(image: Texture, adjustments: Mapping[int, tuple[float, float]], /) -> object:
        scale, bias = zip(*(adjustments.get(channel, (1.0, 0.0)) for channel in range(4)), strict=True)
        built = network.shader(
            "UsdUVTexture",
            file=sdf.AssetPath(image.asset),
            sourceColorSpace=PREVIEW_ENCODINGS.get(image.source_space, ""),
            wrapS=image.wrap[0],
            wrapT=image.wrap[1],
            st=placed(image.coordinates),
            fallback=gf.Vec4f(*image.fallback),
            scale=gf.Vec4f(*map(float, scale)),
            bias=gf.Vec4f(*map(float, bias)),
        )
        if image.source_space:
            shade.Shader.GetInput(built, "file").GetAttr().SetColorSpace(image.source_space)
        return built

    samples = tuple((name, value) for name, value in values.items() if isinstance(value, Sample))
    outputs = {
        name: network.output(shader, output)
        for image in dict.fromkeys(sample.texture for _, sample in samples)
        for node in texture_nodes(tuple((name, sample) for name, sample in samples if sample.texture == image))
        for shader in (texture(image, node.adjustments),)
        for name, output in node.links.items()
    }
    constants = {
        name: value for name, value in values.items() if not isinstance(value, Sample) and (terminal is not None or value != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue())
    }
    transparent = "opacity" in constants.keys() | outputs.keys() and sdr.ShaderNode.GetShaderInput(definition, "opacityMode")
    inputs = constants | ({"opacityMode": "presence"} if transparent else {})
    surface = network.shader(identifier, **inputs, **outputs) if terminal is None else terminal
    if terminal is not None:
        for name, value in (inputs | outputs).items():
            port = shade.Shader.CreateInput(terminal, name, property_type(sdr.ShaderNode.GetShaderInput(definition, name)))
            if not isinstance(value, shade.Output):
                port.DisconnectSource()
            supply(port, value)
    for name in inputs:
        if property_type(sdr.ShaderNode.GetShaderInput(definition, name)) in COLORS:
            shade.Shader.GetInput(surface, name).GetAttr().SetColorSpace(REC709_SCENE)
    if "normal" in values and meshes.charts.primary:
        material.CreateInput("frame:stPrimvarName", TYPES.String).Set(meshes.charts.primary)
    connect(material.CreateSurfaceOutput(), network.output(surface, "surface"))
    if "displacement" in values:
        connect(material.CreateDisplacementOutput(), network.output(surface, "displacement"))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["PreviewFields", "area_mix", "author_preview", "conductor_preview", "evaluated", "open_pbr_preview"]
