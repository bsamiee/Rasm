using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Panes {
    internal static unsafe IO<Unit> Glazed(Target target, ImageFilter.Glazed glazed) {
        (Glass pane, PixelExtent canvas) = (glazed.Pane, glazed.Canvas);
        Vector2 size = new(canvas.Width, canvas.Height);
        float thickness = (float)pane.Thickness.Pixels(canvas);
        float corner = (float)pane.Corner.Pixels(canvas);
        float bezel = (float)pane.Bezel.Pixels(canvas);
        bool shaped = corner > 0f || bezel > 0f;
        return target.Scope.Record(nameof(NativeMethods.effect_layer_plan), pins => new effect_layer_drawing {
            layer = new effect_layer {
                body = new effect_layer_body {
                    material = ShadingTypes.metal_surface_properties_dielectric with {
                        roughness = pane.Roughness,
                        ior = pane.RefractiveIndex,
                        dispersion = pane.Dispersion,
                        transmission = (glazed.Working.Linear(pane.Tint) with { W = 1f }).AsVector128(),
                        transmission_depth = thickness,
                    },
                    backing = new effect_layer_backing {
                        thickness = thickness, distance = (float)pane.Distance.Pixels(canvas), roughness = pane.BackRoughness, saturation = 1f, brightness = 1f, opacity = 1f,
                    },
                    light = new effect_layer_light { origin = -size / 2f, white = 100f, lamps = (uint)pane.Lamps.Count },
                    outline = new effect_layer_outline {
                        source = shaped ? effect_layer_outline_source.regions : effect_layer_outline_source.bounds, bezel = new Vector2(bezel, 0f), rise = bezel > 0f ? thickness : 0f,
                        section = NativeMethods.effect_layer_section_round, center = new Vector2(0.5f), stretch = Vector2.One,
                    },
                    front = Side(pane, canvas, pane.Front, pane.Grain, pins), back = Side(pane, canvas, pane.Back, None, pins), regions = shaped ? 1u : 0u,
                },
                regions = pins.Of<effect_layer_region>(shaped
                    ? new[] { new effect_layer_region { rectangle = Vector128.Create(0f, 0f, size.X, size.Y), radii = Vector128.Create(corner), smoothness = 1f } } : []),
                lamps = pins.Of<metal_light>(pane.Lamps.Map(lamp => Placed(lamp, canvas.ShortSide)).ToArray()),
            },
            margin = new Vector4(-glazed.Origin.X, -glazed.Origin.Y, glazed.Origin.X + target.Extent.Width - size.X, glazed.Origin.Y + target.Extent.Height - size.Y),
            pixel = 1f, encoding = ColorEncoding.Linear(glazed.Working).Stored, reads = 64u, across = metal_wrap_mode_code.clamp, down = metal_wrap_mode_code.clamp,
        }, target.Extent, ((uint)effect_layer_role.picture, target.Destination), [((uint)effect_layer_role.layer, Some(target.Source))]);
    }

    private static unsafe effect_layer_face Side(Glass pane, PixelExtent canvas, Option<FieldPressing> figure, Option<GlassGrain> grain, PinnedMemory pins) {
        float pitch = (float)pane.Pitch.Pixels(canvas);
        return new() {
            pressing = figure.Map(held => held.Parameters(pins, path: 0u) with {
                pitch = pitch * held.Pitch,
                origin = pitch * held.Origin,
                depth = pitch * held.Depth,
                fillet = pitch * held.Fillet,
            }).IfNone(default(field_pressing)),
            brushing = grain.Map(held => {
                float width = (float)held.Width.Pixels(canvas);
                return new effect_layer_brushing { pitch = new Vector2(width), depth = width * held.Depth, octaves = held.Octaves.Parameters(), seed = (uint)held.Seed };
            }).IfNone(default(effect_layer_brushing)),
        };
    }

    private static metal_light Placed(EffectLamp lamp, float meter)
        => LampRecords.Parameters(lamp) switch {
            { shape: metal_light_shape.distant } far => far,
            var near => near with { center = meter * near.center, across = meter * near.across, up = meter * near.up },
        };
}
