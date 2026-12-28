using System.ComponentModel;
using System.Numerics;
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

    private static unsafe IO<Unit> Selected(CommandScope scope, FieldChain<Picture> chain, Option<MPSImage> source, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from selected in scope.Record(nameof(NativeMethods.imaging_selection_plan), pins => new imaging_selection {
               canvas = new imaging_canvas { extent = new Vector2(extent.Width, extent.Height) / extent.ShortSide }, fields = pins.Of(chain.Bytes),
           }, (imaging_selection_role.matte, destination), [
               (imaging_selection_role.picture, source),
               .. chain.Pictures.Map(static (picture, index) => (imaging_selection_role.followed + (uint)index, new PlannedSource(picture))),
           ])
           select selected;

    internal static Work Encode(ProceduralField.Peaks peaks, PixelExtent extent)
        => Work.Draw(peaks, extent, static (scope, held, destination) => scope.Record(nameof(Planners.imaging_peak_key_plan), _ => new imaging_peak_key {
            light = new Light_weights { rgb = held.Working.Luminance }, size = held.Size, stops = held.Stops, within = held.Within,
        }, (imaging_peak_key_role.matte, destination), [(imaging_peak_key_role.picture, held.Input)]));

    // --- [FIELDS]

    internal static Fin<FieldChain<Picture>> Chain(
        Picture canvas, Seq<Mask> masks, metal_pixel_alpha alpha, Option<Picture> before = default, ReadOnlyMemory<byte> record = default) {
        Option<Field> selected = masks.Fold(before.Map(static held => Field.Of(Some(held))), (held, mask) => Some(Joined(held, mask, alpha)));
        int half = masks.Count / 2;
        return selected.Map(field => FieldRecord.Ordered(field.Shown.Record).Count > ShadingTypes.field_steps_limit && half > 0
            ? Chain(canvas, masks.Skip(half), alpha, Some<Picture>(new Picture.Masked(canvas, masks.Take(half).Strict()) { Before = before }), record)
            : masks.Bind(static mask => Keys(mask.Key)).TraverseM(static key => Fault.Unless(key.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, key)).As()
                .Bind(_ => new FieldGraph(field) { Added = (Measured(), 1) }.Lowered(record))).IfNone(() => new FieldChain<Picture>(record, default, []));
    }

    [Description("Type of the field that measures a color for a mask")]
    private static unsafe nint Measured() => (nint)NativeMethods.imaging_key_type();

    private static Field Joined(Option<Field> before, Mask mask, metal_pixel_alpha canvas) {
        Seq<MaskKey> keys = Keys(mask.Key);
        Field read = Field.Of(mask.Matte, keys.Exists(static key => key.Measure is imaging_measure.distance or imaging_measure.facing) ? Sampling.Nearest : Sampling.Linear);
        metal_pixel_alpha alpha = mask.Matte.Map(static matte => matte.Content.Code()).IfNone(canvas);
        Field keyed = keys.Tail.Fold(Keyed(keys[0], read, alpha), (held, key) => Field.Max(held, Keyed(key, read, alpha)));
        bool complement = mask.Inverted != (before.IsNone && mask.Operation == MaskOperation.Subtract);
        Field stated = complement ? Field.Abs(keyed, 1f) : keyed;
        return before.Map(held => mask.Operation.Switch((Before: held, Stated: stated),
            add: static pair => Field.Max(pair.Before, pair.Stated), subtract: static pair => pair.Before - pair.Stated, multiply: static pair => pair.Before * pair.Stated)).IfNone(stated);
    }

    private static Seq<MaskKey> Keys(MaskKey key) => key.Cons(key.Or.ToSeq().Bind(Keys)).Strict();

    private static Field Keyed(MaskKey key, Field picture, metal_pixel_alpha alpha) {
        LevelRange levels = key.Levels.IfNone(static () => new LevelRange(float.NegativeInfinity, float.PositiveInfinity));
        return Field.Of(new imaging_key {
            measure = key.Measure, alpha = key.Covering ? metal_pixel_alpha.opaque : alpha, light = new Light_weights { rgb = key.Axis }, stops = key.Stops.Flag,
            answer = key.Levels.IsNone ? imaging_key_answer.value : key.Outside ? imaging_key_answer.outside : imaging_key_answer.window,
            low = levels.Low, high = levels.High, softness = key.Softness,
        }).Reading(static (ref imaging_key held) => ref held.source, picture).Each;
    }
}
