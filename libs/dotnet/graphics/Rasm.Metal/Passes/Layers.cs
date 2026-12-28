using System.ComponentModel;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture laid on those beneath it, and what of it shows: a matte prepared as a picture, or fields that read the picture beneath")]
internal sealed record LaidPicture(imaging_layer Settings, Picture Picture) {
    internal Option<Picture> Transmission { get; init; }
    internal Option<Picture> Mask { get; init; }
    internal Option<FieldChain> Fields { get; init; }

    internal Seq<Picture> Named => Picture.Cons(Transmission.ToSeq() + Mask.ToSeq()).Strict();

    internal Seq<Picture> Followed => Fields.ToSeq().Bind(static chain => chain.Pictures).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Layers {
    [Description("Pictures one stack can name, those its fields read included")]
    internal const int Most = 8 * sizeof(ulong) - (int)imaging_layers_role.laid;

    internal static Fin<LaidPicture> Laid(Picture.Composited composited)
        => from lit in Fault.Unless(composited.Space is { White: > 0f and < float.PositiveInfinity } and (BlendingSpace.Display or BlendingSpace.Signal
                   or BlendingSpace.SceneLinear { Grey: > 0f and < float.PositiveInfinity } or BlendingSpace.Logarithmic { Grey: > 0f and < float.PositiveInfinity, Latitude: > 1f }),
               ImagingReason.Range, composited.Space)
           let matte = composited.Masks is [{ Inverted: false, Matte: var only } mask] && mask.Operation != MaskOperation.Subtract && mask.Key == MaskKey.Value ? only : None
           from fields in composited.Masks.IsEmpty || matte.IsSome
               ? Option<FieldChain>.None
               : Selections.Chain(composited.Backdrop, composited.Masks, shading_color_alpha.premultiplied).Map(Some)
           select new LaidPicture(Stated(composited.Space, composited.Mode) with { opacity = composited.Opacity, alpha = composited.Alpha.Code(), seed = composited.Seed }, composited.Layer) {
               Transmission = composited.Transmission, Mask = matte, Fields = fields,
           };

    internal static imaging_layer Stated(BlendingSpace space, BlendingMode mode)
        => new() { blending = space.Parameters(mode), opacity = 1f, alpha = shading_blend_operator.source_over };

    internal static unsafe PlannedOperation Stated(Picture backdrop, Seq<LaidPicture> layers) {
        Picture[] named = [.. layers.Bind(static layer => layer.Named).Distinct()];
        Seq<FieldChain> chains = layers.Choose(static layer => layer.Fields).Strict();
        imaging_layer[] records = [.. layers.Zip(layers.Scan(0u, static (count, layer) => count + layer.Fields.IsSome.Flag).Tail, (layer, count) => layer.Settings with {
            picture = Number(layer.Picture), transmission = layer.Transmission.Map(Number).IfNone(default(shading_texture_table)), mask = layer.Mask.Map(Number).IfNone(default(shading_texture_table)),
            fields = layer.Fields.IsSome ? count : 0u,
        })];
        return PlannedOperation.Of(nameof(Planners.imaging_layers_plan), pins => new imaging_layers {
            layers = pins.Of<imaging_layer>(records), layer_count = (nuint)records.Length,
            fields = (void**)pins.Of<nint>(chains.Map(chain => (nint)pins.Of(chain.Bytes)).ToArray()), field_count = (nuint)chains.Count,
        }, imaging_layers_role.picture, [
            (imaging_layers_role.ground, backdrop),
            .. (toSeq(named) + chains.Bind(static chain => chain.Pictures)).Map(static (picture, index) => (imaging_layers_role.laid + (uint)index, new PlannedSource(picture))),
        ]);

        shading_texture_table Number(Picture picture) => new() { handle = (ulong)System.Array.IndexOf(named, picture) + 1UL };
    }
}
