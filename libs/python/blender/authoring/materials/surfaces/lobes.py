"""The highlights and scattered light of a surface under a coat, with fluorescence in Cycles and EEVEE."""

from collections.abc import Mapping
from typing import Final, TYPE_CHECKING

import bpy

from rasm.materials.surfaces.closures import Bsdf, bsdf, conductor_bsdf, mix_shader, usual_value
from rasm.materials.surfaces.inputs import arithmetic, blended, brightest, is_color, mean_share, ports, product, unit_factor, value_or
from rasm.materials.surfaces.normals import widened_lobe
from rasm.nodes.expressions.values import Expr, Input, vector_math

if TYPE_CHECKING:
    from rasm.materials.surfaces.fields import SurfaceFields

# --- [VALUES] ---------------------------------------------------------------------------

_RIM: Final = (6.0 / 7.0) ** 5
_WHITE: Final = (1.0, 1.0, 1.0, 1.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def shaded(surface: "SurfaceFields", kind: Bsdf, core: Mapping[str, Input], /) -> tuple[Expr, Expr, Expr]:
    """Gives each renderer its closures and a plain surface for mixing the properties of several layers."""
    plain = _closure(surface, kind, core)
    body = _oriented(surface, kind, core, plain)
    if surface.fluoresced is None:
        return body, body, plain
    normal = core.get("geometry_normal")
    rear = product(0.5, core.get("geometry_thin_walled", 0.0))
    dielectric = arithmetic("SUBTRACT", 1.0, core.get("base_metalness", 0.0))
    share = product(product(core.get("geometry_opacity", 1.0), dielectric), arithmetic("SUBTRACT", 1.0, value_or(surface.conductor_share, 0.0)))

    def under(index: Input, axis: Input, tint: Input, /) -> Input:
        reflected = Expr.of(bpy.types.ShaderNodeFresnel, index, axis, socket_type=bpy.types.NodeSocketFloat)
        return product(tint, arithmetic("SUBTRACT", 1.0, reflected))

    bare = under(core.get("specular_ior", 1.5), normal, _WHITE)
    film = under(core.get("thin_film_ior", 1.5), normal, _WHITE)
    face = blended(core.get("thin_film_weight", 0.0), bare, film)
    coat = under(core.get("coat_ior", 1.5), core.get("geometry_coat_normal", normal), core.get("coat_color", _WHITE))
    cover = product(share, product(face, blended(core.get("coat_weight", 0.0), _WHITE, coat)))

    def diffuse(color: Input, /) -> Expr:
        front = Expr.of(bpy.types.ShaderNodeBsdfDiffuse, color, 0.0, normal, socket_type=bpy.types.NodeSocketShader)
        back = Expr.of(bpy.types.ShaderNodeBsdfTranslucent, color, normal, socket_type=bpy.types.NodeSocketShader)
        return mix_shader(rear, front, back)

    def added(light: Expr, /) -> Expr:
        return Expr.of(bpy.types.ShaderNodeAddShader, body, light, socket_type=bpy.types.NodeSocketShader)

    arrived = Expr.of(bpy.types.ShaderNodeShaderToRGB, diffuse(_WHITE), socket="Color", socket_type=bpy.types.NodeSocketColor)
    absorbed = arithmetic("MAXIMUM", vector_math("DOT_PRODUCT", arrived, surface.excitation), 0.0)
    emitted = Expr.of(bpy.types.ShaderNodeEmission, product(cover, surface.fluorescence_color), absorbed, socket_type=bpy.types.NodeSocketShader)
    return added(diffuse(product(cover, surface.fluoresced))), added(emitted), plain


def _oriented(surface: "SurfaceFields", kind: Bsdf, core: Mapping[str, Input], plain: Expr, /) -> Expr:
    """Gives the nap, the scattered light and the part that returns to its lamp their own normals."""
    turned = value_or(surface.retroreflection, 0.0)
    if surface.spread_normal is None and surface.fuzz_normal is None and turned == 0.0:
        return plain if surface.flash is None else _closure(surface, kind, core, surface.flash)
    spread = core.get("subsurface_weight", 0.0) if surface.spread_normal is not None else 0.0
    fuzz = core.get("fuzz_weight", 0.0) if surface.fuzz_normal is not None else 0.0
    visible = core.get("geometry_opacity", 1.0)
    terms = {
        **core,
        **({"fuzz_weight": 0.0} if surface.fuzz_normal is not None else {}),
        **({"subsurface_weight": 0.0, "base_weight": product(core.get("base_weight", 1.0), arithmetic("SUBTRACT", 1.0, spread))} if surface.spread_normal is not None else {}),
    }

    def mirror(weight: Input, /) -> Expr:
        return _closure(surface, kind, {**terms, "specular_weight": weight}, surface.flash)

    body = mirror(core.get("specular_weight", 1.0))
    if turned != 0.0:
        incoming = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Incoming", socket_type=bpy.types.NodeSocketVector)
        returned = bsdf({**terms, "base_weight": 0.0, "base_metalness": 0.0, "transmission_weight": 0.0, "coat_weight": 0.0, "emission_luminance": 0.0, "geometry_normal": incoming}, kind=kind)
        body = mix_shader(turned, body, Expr.of(bpy.types.ShaderNodeAddShader, mirror(0.0), returned, socket_type=bpy.types.NodeSocketShader))
    if spread != 0.0:
        color = product(core.get("subsurface_color", _WHITE), product(visible, product(spread, arithmetic("SUBTRACT", 1.0, core.get("base_metalness", 0.0)))))
        scattered = Expr.of(
            bpy.types.ShaderNodeSubsurfaceScattering,
            inputs=ports((
                ("Color", color),
                ("Scale", core.get("subsurface_radius")),
                ("Radius", core.get("subsurface_radius_scale")),
                ("IOR", core.get("specular_ior")),
                ("Anisotropy", core.get("subsurface_scatter_anisotropy")),
                ("Normal", surface.spread_normal),
            )),
            socket_type=bpy.types.NodeSocketShader,
        )
        body = Expr.of(bpy.types.ShaderNodeAddShader, body, scattered, socket_type=bpy.types.NodeSocketShader)
    if fuzz != 0.0:
        tint = product(core.get("fuzz_color", _WHITE), product(fuzz, visible))
        sheen = Expr.of(bpy.types.ShaderNodeBsdfSheen, tint, core.get("fuzz_roughness"), surface.fuzz_normal, socket_type=bpy.types.NodeSocketShader)
        return Expr.of(bpy.types.ShaderNodeAddShader, body, sheen, socket_type=bpy.types.NodeSocketShader)
    return body


def _closure(surface: "SurfaceFields", kind: Bsdf, core: Mapping[str, Input], flash: Input[float] | None = None, /) -> Expr:
    """Builds the body and the metal of a surface, each under both highlights."""
    share = value_or(surface.haze, 0.0)
    unturned = {name: term for name, term in core.items() if name not in {"specular_roughness_anisotropy", "geometry_tangent"}} | ports((("specular_roughness", surface.haze_roughness),))
    wide = unturned | widened_lobe(unturned, "specular", surface.uv_map, surface.haze_orientation, surface.slope_variance)
    if flash is None and surface.conductor_color is None and not is_color(share):
        body = _hazed(kind, core, wide, share)
    else:
        narrow, broad = ({**terms, "base_metalness": 0.0} for terms in (core, wide))
        dielectric = _hazed(kind, narrow, broad, share) if flash is None else _flashed(surface, kind, narrow, broad, flash)
        conductor = {"base_metalness": 1.0, "base_color": value_or(surface.conductor_color, core["base_color"])}
        body = mix_shader(core.get("base_metalness", 0.0), dielectric, _hazed(kind, {**core, **conductor}, {**wide, **conductor}, share))
    if surface.conductor_ior is None:
        return body
    metal = mix_shader(unit_factor(mean_share(share)), *(conductor_bsdf(surface.conductor_ior, value_or(surface.conductor_extinction, 0.0), terms) for terms in (core, wide)))
    return mix_shader(value_or(surface.conductor_share, 1.0), body, metal)


def _flashed(surface: "SurfaceFields", kind: Bsdf, core: Mapping[str, Input], wide: Mapping[str, Input], flash: Input[float], /) -> Expr:
    """Shows the light that fibers or layers inside a body send back as a highlight of their own under its face, in place of a share of the rest.

    Light bends as it leaves, so that highlight is wider by the index of the body than it is inside. It lies under the coat
    where there is one and under the bare face beside it, so a varnish worn through keeps its shine.

    Returns:
        One closure of the body and what flashes in it.
    """
    index, base = core.get("specular_ior", usual_value(kind, "specular_ior")), core["base_color"]
    share = unit_factor(flash)
    lobe = ports((("specular_roughness", value_or(surface.haze_roughness, core["specular_roughness"])), ("geometry_normal", value_or(surface.flash_normal, core.get("geometry_normal")))))
    lobe |= widened_lobe(lobe, "specular", surface.uv_map, surface.haze_orientation, surface.slope_variance)
    wider = {"specular_roughness": arithmetic("MINIMUM", product(lobe["specular_roughness"], arithmetic("POWER", index, 0.5)), 1.0)}
    face = {"coat_ior": index, "coat_roughness": core["specular_roughness"], "coat_darkening": 0.0, **ports((("geometry_coat_normal", core.get("geometry_normal")),))}
    coat = {name: term for name, term in core.items() if name.startswith(("coat_", "geometry_coat_"))}
    over = ports((name, core.get(name)) for name in ("geometry_opacity", "fuzz_weight", "fuzz_color", "fuzz_roughness", "emission_color", "emission_luminance"))
    color = value_or(surface.flash_color, base)
    bare, coated = (bsdf({**over, "base_metalness": 1.0, "base_color": color, **lobe, **wider, **layer, "coat_weight": 1.0}, kind=kind) for layer in (face, coat))
    rest = arithmetic("DIVIDE", arithmetic("MAXIMUM", arithmetic("SUBTRACT", base, product(color, share)), 0.0), arithmetic("MAXIMUM", arithmetic("SUBTRACT", 1.0, share), 1e-4))
    matte = {} if surface.flash_color is None else {"base_color": rest}
    body = _hazed(kind, {**core, **matte}, {**wide, **matte}, value_or(surface.haze, 0.0))
    return mix_shader(share, body, mix_shader(value_or(surface.flash_coat, value_or(surface.coat_weight, 0.0)), bare, coated))


def _hazed(kind: Bsdf, core: Mapping[str, Input], wide: Mapping[str, Input], share: Input, /) -> Expr:
    """Gives the wide highlight of a body or a metal its share of each band.

    Cycles cuts a color off at 1, and a pale surface with a colored share asks for more. Both closures then
    take what fits, and a mirror over them gives the rest of the wide highlight. The edge tint of a metal
    holds that mirror at 82 degrees to the share it adds head-on, as the two already whiten toward the rim.

    Returns:
        One closure of both, with the mirror over them where it adds light.
    """
    if not is_color(share):
        return mix_shader(unit_factor(share), bsdf(core, kind=kind), bsdf(wide, kind=kind))
    metallic = core["base_metalness"] == 1.0
    tint = "base_color" if metallic else "specular_color"
    color = core.get(tint, _WHITE)
    kept, taken = product(color, arithmetic("SUBTRACT", 1.0, share)), product(color, share)
    filled = brightest(kept)
    area = arithmetic("SUBTRACT", 1.0, filled)
    both = mix_shader(area, bsdf({**core, tint: arithmetic("DIVIDE", kept, filled)}, kind=kind), bsdf({**wide, tint: arithmetic("MINIMUM", arithmetic("DIVIDE", taken, area), 1.0)}, kind=kind))
    left = arithmetic("MAXIMUM", arithmetic("SUBTRACT", taken, area), 0.0)
    if (most := brightest(left)) == 0.0:
        return both
    bands = arithmetic("DIVIDE", left, most)
    edge = {"base_metalness": 1.0, "specular_color": arithmetic("DIVIDE", bands, arithmetic("ADD", bands, _RIM / (1.0 - _RIM)))} if metallic else {"base_weight": 0.0}
    veiled = product(bands, blended(core.get("coat_weight", 0.0), _WHITE, core.get("coat_color", _WHITE)))
    mirror = {**{name: term for name, term in wide.items() if name.startswith(("specular_", "thin_film_", "geometry_normal", "geometry_tangent"))}, **edge, tint: veiled}
    seen = Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((0, product(most, core.get("geometry_opacity", 1.0))), (2, bsdf(mirror, kind=kind))), socket=0, socket_type=bpy.types.NodeSocketShader)
    return Expr.of(bpy.types.ShaderNodeAddShader, both, seen, socket_type=bpy.types.NodeSocketShader)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
