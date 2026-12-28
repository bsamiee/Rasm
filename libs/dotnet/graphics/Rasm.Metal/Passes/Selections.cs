using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Selections {
    internal static Fin<Work> Plan(Picture.Masked pass)
        => Chain(pass.Input, pass.Masks, pass.Input.Content.Code(), pass.Before).Map(chain => Work.Operation((pass.Input, Chain: chain), pass.Input, static (held, size, _) => Stated(held.Input, held.Chain, size)));

    private static unsafe PlannedOperation Stated(Picture input, FieldChain chain, PixelExtent size)
        => PlannedOperation.Of(nameof(NativeMethods.imaging_selection_plan), pins => new imaging_selection {
            canvas = new imaging_canvas { extent = new Vector2(size.Width, size.Height) / size.ShortSide }, fields = pins.Of(chain.Bytes),
        }, imaging_selection_role.matte, [
            (imaging_selection_role.picture, input), .. chain.Pictures.Map(static (picture, index) => (imaging_selection_role.followed + (uint)index, new PlannedSource(picture))),
        ]);

    // --- [FOREGROUND]

    [Description("Parts a picture. One of a clip goes on from the edge of the one before, which its stream keeps")]
    internal static PlannedOperation Stated(ForegroundFilter parts, Picture input, Option<(Picture Vectors, shading_motion_field Field)> motion = default, double interval = 0d)
        => PlannedOperation.Of(nameof(Planners.imaging_foreground_plan), parts.Edge.Parameters(interval: (float)interval, motion: motion.Map(static held => held.Field).IfNone(default(shading_motion_field)), origin: default, whole: default, halvings: 0), parts.Part.Map(
            cutout: imaging_foreground_role.cutout, subject: imaging_foreground_role.subject, backdrop: imaging_foreground_role.backdrop, coverage: imaging_foreground_role.coverage,
            composed: imaging_foreground_role.composed), [
            (imaging_foreground_role.picture, input), (imaging_foreground_role.matte, parts.Matte), (imaging_foreground_role.scene, parts.Scene), (imaging_foreground_role.motion, motion.Map(static held => held.Vectors)),
            (imaging_foreground_role.cutout, parts.Lit.Map(static lit => lit.Cutout)), (imaging_foreground_role.backdrop, parts.Lit.Map(static lit => lit.Backdrop)),
        ]);

    // --- [FIELDS]

    internal static Fin<FieldChain> Chain(
        Picture canvas, Seq<Mask> masks, shading_color_alpha alpha, Option<Picture> before = default, ReadOnlyMemory<byte> record = default) {
        Option<Field> selected = masks.Fold(before.Map(static held => Field.Of(Some(held))), (held, mask) => Some(Joined(held, mask, alpha)));
        int half = masks.Count / 2;
        return selected.Map(field => Field.Ordered(field.Shown).Count > ShadingTypes.field_steps_limit && half > 0
            ? Chain(canvas, masks.Skip(half), alpha, Some<Picture>(new Picture.Masked(canvas, masks.Take(half).Strict()) { Before = before }), record)
            : masks.Bind(static mask => Keys(mask.Key)).TraverseM(static key => Fault.Unless(key.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, key)).As()
                .Bind(_ => new FieldGraph(field) { Added = (Measured(), 1) }.Lowered(record))).IfNone(() => new FieldChain(record, default, []));
    }

    [Description("Type of the field that measures a color for a mask")]
    private static unsafe nint Measured() => (nint)NativeMethods.imaging_key_type();

    private static Field Joined(Option<Field> before, Mask mask, shading_color_alpha canvas) {
        Seq<MaskKey> keys = Keys(mask.Key);
        Field read = Field.Of(mask.Matte, keys.Exists(static key => key.Measure is PixelMeasure.Distance or PixelMeasure.Facing) ? Sampling.Nearest : Sampling.Linear);
        shading_color_alpha alpha = mask.Matte.Map(static matte => matte.Content.Code()).IfNone(canvas);
        Field keyed = keys.Tail.Fold(Keyed(keys[0], read, alpha), (held, key) => Field.Max(held, Keyed(key, read, alpha)));
        bool complement = mask.Inverted != (before.IsNone && mask.Operation == MaskOperation.Subtract);
        Field stated = complement ? Field.Abs(keyed, 1f) : keyed;
        return before.Map(held => mask.Operation.Switch((Before: held, Stated: stated),
            add: static pair => Field.Max(pair.Before, pair.Stated), subtract: static pair => pair.Before - pair.Stated, multiply: static pair => pair.Before * pair.Stated)).IfNone(stated);
    }

    private static Seq<MaskKey> Keys(MaskKey key) => key.Cons(key.Or.ToSeq().Bind(Keys)).Strict();

    private static Field Keyed(MaskKey key, Field picture, shading_color_alpha alpha) {
        LevelRange levels = key.Levels.IfNone(static () => new LevelRange(float.NegativeInfinity, float.PositiveInfinity));
        return Field.Of(new imaging_key {
            measure = key.Measure, alpha = key.Covering ? shading_color_alpha.opaque : alpha, light = new imaging_light_weights { rgb = key.Axis }, stops = key.Stops.Flag,
            answer = key.Levels.IsNone ? imaging_key_answer.value : key.Outside ? imaging_key_answer.outside : imaging_key_answer.window,
            low = levels.Low, high = levels.High, softness = key.Softness,
        }).Reading(static (ref imaging_key held) => ref held.source, picture).Each;
    }
}
