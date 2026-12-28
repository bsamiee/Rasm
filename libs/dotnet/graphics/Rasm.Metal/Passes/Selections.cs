using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Selections {
    internal static Fin<Work> Plan(Picture.Masked pass)
        => Chain(pass.Input, pass.Masks, pass.Input.Content.Code(), pass.Before).Map(chain => Work.Transform(pass.Input, chain, Selected));

    private static unsafe IO<Unit> Selected(CommandScope scope, FieldChain<Picture> chain, MPSImage source, MPSImage destination)
        => from extent in IO.lift(source.Dimensions)
           from pictures in chain.Pictures.MapM(scope.Image)
           from selected in scope.Record(nameof(NativeMethods.imaging_selection_plan), pins => new imaging_selection { fields = pins.Of(chain.Bytes) }, extent,
               ((uint)imaging_selection_role.matte, destination),
               ((uint)imaging_selection_role.picture, Some(source)).Cons(pictures.Map(static (picture, index) => ((uint)imaging_selection_role.followed + (uint)index, Some(picture)))))
           select selected;

    // --- [FIELDS]

    internal static unsafe Fin<FieldChain<Picture>> Chain(
        Picture canvas, Seq<Mask> masks, metal_pixel_alpha alpha, Option<Picture> before = default, ReadOnlyMemory<byte> record = default) {
        Seq<FieldNode<Picture>> fields = masks.Fold(before.ToSeq().Map(static held => FieldNode<Picture>.Over(Some(held))), (held, mask) => Joined(held, mask, alpha));
        int half = masks.Count / 2;
        return fields.IsEmpty ? new FieldChain<Picture>(record, default, [])
            : fields.Count > ShadingTypes.field_steps_limit && half > 0
                ? Chain(canvas, masks.Skip(half), alpha, Some<Picture>(new Picture.Masked(canvas, masks.Take(half).Strict()) { Before = before }), record)
                : masks.Bind(static mask => Keys(mask.Key)).TraverseM(static key => Fault.Unless(key.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, key)).As()
                    .Bind(_ => new FieldGraph<Picture>(fields) { Results = [(uint)fields.Count], Added = ((nint)NativeMethods.imaging_key_type(), 1) }.Lowered(record));
    }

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

    private static FieldNode<Picture> Combined(field_operation operation, uint first, uint second = 0u, float other = 0f)
        => FieldNode<Picture>.Of(field_kind.combination, new field_combination { operation = operation, first = first, second = second, other = new Vector4(other), share = 1f });
}
