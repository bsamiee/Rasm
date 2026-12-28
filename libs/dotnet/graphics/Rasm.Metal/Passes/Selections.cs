using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics.Distributions;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Selections {
    internal static Fin<Work> Plan(Picture.Masked pass)
        => Chain(pass.Input, pass.Masks, pass.Input.Content.Code(), pass.Before).Map(chain => Work.Transform(pass.Input, chain, static (scope, held, source, destination) => Selected(scope, held, Some(source), destination)));

    [Description("Where a noise stands above the level that leaves the share asked for, as an even cover, as its height there, or as a mix of the two")]
    internal static Fin<Work> Patched(ProceduralField.Patches patches, PixelExtent extent) {
        return Drawn(patches is { Reach: > 0f, Share: > 0f } ? Raised() : [FieldNode<Picture>.Of(field_kind.value, new field_value())], extent);

        Seq<FieldNode<Picture>> Raised() {
            const double Crest = 3.5d;
            double lift = Normal.InvCDF(0d, 1d, double.Min(patches.Share, double.BitDecrement(1d)));
            FieldNode<Picture> noise = FieldNode<Picture>.Of(field_kind.noise, new field_noise {
                wavelength = new Vector3(patches.Reach * float.Max(patches.Stretch, 1f), patches.Reach, 0f), basis = metal_noise_basis_code.perlin,
                seed = patches.Seed.Hashed,
                octaves = new metal_octaves_parameters {
                    detail = float.Clamp(float.Log2(patches.Reach / patches.Finest), 0f, (float)metal_octaves_limit.count - 1f), roughness = float.Exp2(1f - patches.Exponent / 2f), lacunarity = 2f,
                },
            });
            FieldNode<Picture> even = Combined(field_operation.above, 1u, other: 1f - patches.Share, lane: field_lane.y);
            Seq<FieldNode<Picture>> height = [
                noise, Combined(field_operation.greatest, 1u, other: (float)-lift), Combined(field_operation.sum, 2u, other: (float)lift),
                Combined(field_operation.product, 3u, other: (float)(1d / (Crest + double.Max(lift, 0.5d - Crest)))),
            ];
            return patches.Rise switch {
                <= 0f => [noise, even],
                >= 1f => height,
                var rise => [.. height, even, Combined(field_operation.over, 5u, 4u, share: rise)],
            };
        }
    }

    [Description("A noise from 0 to 1 about one half, over a frame that moves and scales it")]
    internal static Fin<Work> Shown(ProceduralField.Noise drawn, PixelExtent extent) {
        field_noise noise = drawn.Source.At(drawn.Time, drawn.Seed);
        Vector3 origin = noise.place.origin;
        Vector2 middle = Vector2.Transform(new Vector2(extent.Width, extent.Height) / 2f, drawn.Frame);
        float side = float.Abs(drawn.Frame.M11) * extent.ShortSide;
        FieldNode<Picture> level = FieldNode<Picture>.Of(field_kind.noise, noise with {
            wavelength = noise.wavelength / side, place = new field_placement { basis = field_basis.side, origin = new Vector3(origin.X - middle.X, middle.Y - origin.Y, origin.Z) / side },
        });
        return Fault.Unless(double.IsFinite(drawn.Time), ImagingReason.Range, drawn.Time).Bind(_ => Drawn(drawn.Source.Swing switch {
            0f => [level],
            var swing => [level, Combined(field_operation.product, 1u, other: swing), Combined(field_operation.sum, 2u, other: 0.5f)],
        }, extent));
    }

    private static Fin<Work> Drawn(Seq<FieldNode<Picture>> fields, PixelExtent extent)
        => Lowered(fields).Map(chain => Work.Draw(chain, extent, static (scope, held, destination) => Selected(scope, held, None, destination)));

    private static unsafe IO<Unit> Selected(CommandScope scope, FieldChain<Picture> chain, Option<MPSImage> source, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from pictures in chain.Pictures.MapM(scope.Image)
           from selected in scope.Record(nameof(NativeMethods.imaging_selection_plan), pins => new imaging_selection {
               canvas = new imaging_canvas { extent = new Vector2(extent.Width, extent.Height) / extent.ShortSide }, fields = pins.Of(chain.Bytes),
           }, extent, ((uint)imaging_selection_role.matte, destination),
               ((uint)imaging_selection_role.picture, source).Cons(pictures.Map(static (picture, index) => ((uint)imaging_selection_role.followed + (uint)index, Some(picture)))))
           select selected;

    // --- [FIELDS]

    internal static Fin<FieldChain<Picture>> Chain(
        Picture canvas, Seq<Mask> masks, metal_pixel_alpha alpha, Option<Picture> before = default, ReadOnlyMemory<byte> record = default) {
        Seq<FieldNode<Picture>> fields = masks.Fold(before.ToSeq().Map(static held => FieldNode<Picture>.Over(Some(held))), (held, mask) => Joined(held, mask, alpha));
        int half = masks.Count / 2;
        return fields.IsEmpty ? new FieldChain<Picture>(record, default, [])
            : fields.Count > ShadingTypes.field_steps_limit && half > 0
                ? Chain(canvas, masks.Skip(half), alpha, Some<Picture>(new Picture.Masked(canvas, masks.Take(half).Strict()) { Before = before }), record)
                : masks.Bind(static mask => Keys(mask.Key)).TraverseM(static key => Fault.Unless(key.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, key)).As()
                    .Bind(_ => Lowered(fields, record));
    }

    private static unsafe Fin<FieldChain<Picture>> Lowered(Seq<FieldNode<Picture>> fields, ReadOnlyMemory<byte> record = default)
        => new FieldGraph<Picture>(fields) { Results = [(uint)fields.Count], Added = ((nint)NativeMethods.imaging_key_type(), 1) }.Lowered(record);

    private static Seq<FieldNode<Picture>> Joined(Seq<FieldNode<Picture>> before, Mask mask, metal_pixel_alpha canvas) {
        Seq<MaskKey> keys = Keys(mask.Key);
        bool apart = keys.Exists(static key => key.Measure is imaging_measure.distance or imaging_measure.facing);
        Seq<FieldNode<Picture>> read = before.Add(FieldNode<Picture>.Over(mask.Matte, apart ? field_sampling.nearest : field_sampling.linear));
        metal_pixel_alpha alpha = mask.Matte.Map(static matte => matte.Content.Code()).IfNone(canvas);
        Seq<FieldNode<Picture>> keyed = keys.Fold(read, (fields, key) => {
            Seq<FieldNode<Picture>> own = fields.Add(Keyed(key, (uint)read.Count, alpha));
            return fields.Count == read.Count ? own : own.Add(Combined(field_operation.greatest, (uint)fields.Count, (uint)own.Count));
        });
        bool complement = mask.Inverted != (before.IsEmpty && mask.Operation == MaskOperation.Subtract);
        Seq<FieldNode<Picture>> stated = complement ? keyed.Add(Combined(field_operation.apart, (uint)keyed.Count, other: 1f)) : keyed;
        return before.IsEmpty ? stated : stated.Add(Combined(
            mask.Operation.Map(add: field_operation.greatest, subtract: field_operation.difference, multiply: field_operation.product), (uint)before.Count, (uint)stated.Count));
    }

    private static Seq<MaskKey> Keys(MaskKey key) => key.Cons(key.Or.ToSeq().Bind(Keys)).Strict();

    private static FieldNode<Picture> Keyed(MaskKey key, uint picture, metal_pixel_alpha alpha) {
        LevelRange levels = key.Levels.IfNone(static () => new LevelRange(float.NegativeInfinity, float.PositiveInfinity));
        return FieldNode<Picture>.Of(field_kind.added, new imaging_key {
            source = picture, measure = key.Measure, alpha = key.Covering ? metal_pixel_alpha.opaque : alpha, light = new Light_weights { rgb = key.Axis }, stops = key.Stops.Flag,
            answer = key.Levels.IsNone ? imaging_key_answer.value : key.Outside ? imaging_key_answer.outside : imaging_key_answer.window,
            low = levels.Low, high = levels.High, softness = key.Softness,
        });
    }

    internal static FieldNode<Picture> Combined(field_operation operation, uint first, uint second = 0u, float other = 0f, float share = 1f, field_lane lane = field_lane.x)
        => FieldNode<Picture>.Of(field_kind.combination, new field_combination {
            operation = operation, first = first, first_lane = lane, second = second, other = new Vector4(other), share = share,
        });
}
