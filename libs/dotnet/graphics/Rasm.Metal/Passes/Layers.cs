using System.ComponentModel;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture laid on those beneath it, and what of it shows: a matte prepared as a picture, or fields that read the picture beneath")]
internal sealed record LaidPicture<TSource>(Layer_parameters Settings, TSource Picture) where TSource : notnull {
    internal Option<TSource> Transmission { get; init; }
    internal Option<TSource> Mask { get; init; }
    internal Option<FieldChain<TSource>> Fields { get; init; }

    internal Seq<TSource> Named => Picture.Cons(Transmission.ToSeq() + Mask.ToSeq()).Strict();

    internal Seq<TSource> Followed => Fields.ToSeq().Bind(static chain => chain.Pictures).Strict();

    internal IO<LaidPicture<TBound>> Bound<TBound>(Func<TSource, IO<TBound>> bind) where TBound : notnull
        => from picture in bind(Picture)
           from transmission in Transmission.Traverse(bind).As()
           from mask in Mask.Traverse(bind).As()
           from fields in Fields.Traverse(chain => chain.Bound(bind)).As()
           select new LaidPicture<TBound>(Settings, picture) { Transmission = transmission, Mask = mask, Fields = fields };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Layers {
    [Description("Pictures one stack can name, those its fields read included")]
    internal const int Most = 8 * sizeof(ulong) - (int)imaging_layers_role.laid;

    internal static Fin<LaidPicture<Picture>> Laid(Picture.Composited composited)
        => from lit in Fault.Unless(composited.Space is { White: > 0f and < float.PositiveInfinity } and (BlendingSpace.Display or BlendingSpace.Signal
                   or BlendingSpace.SceneLinear { Grey: > 0f and < float.PositiveInfinity } or BlendingSpace.Logarithmic { Grey: > 0f and < float.PositiveInfinity, Latitude: > 1f }),
               ImagingReason.Range, composited.Space)
           let matte = composited.Masks is [{ Inverted: false, Matte: var only } mask] && mask.Operation != MaskOperation.Subtract && mask.Key == MaskKey.Value ? only : None
           from fields in composited.Masks.IsEmpty || matte.IsSome
               ? Option<FieldChain<Picture>>.None
               : Selections.Chain(composited.Backdrop, composited.Masks, metal_pixel_alpha.premultiplied).Map(Some)
           select new LaidPicture<Picture>(Stated(composited.Space, composited.Mode) with { opacity = composited.Opacity, alpha = composited.Alpha.Code(), seed = composited.Seed }, composited.Layer) {
               Transmission = composited.Transmission, Mask = matte, Fields = fields,
           };

    internal static Layer_parameters Stated(BlendingSpace space, BlendingMode mode)
        => new() { blending = space.Parameters(mode), opacity = 1f, alpha = Pixel_alpha_composition_mode_code.src_over };

    internal static unsafe IO<Unit> Draw(CommandScope scope, Seq<LaidPicture<MPSImage>> layers, MPSImage ground, MPSImage destination) {
        MPSImage[] named = [.. layers.Bind(static layer => layer.Named).Distinct()];
        Seq<FieldChain<MPSImage>> chains = layers.Choose(static layer => layer.Fields).Strict();
        Layer_parameters[] records = [.. layers.Zip(layers.Scan(0u, static (count, layer) => count + layer.Fields.IsSome.Flag).Tail, (layer, count) => layer.Settings with {
            picture = Number(layer.Picture), transmission = layer.Transmission.Map(Number).IfNone(default(metal_table_texture)), mask = layer.Mask.Map(Number).IfNone(default(metal_table_texture)),
            fields = layer.Fields.IsSome ? count : 0u,
        })];
        return from extent in IO.lift(destination.Dimensions)
               from drawn in scope.Record(nameof(Planners.imaging_layers_plan), pins => new imaging_layers {
                   layers = pins.Of<Layer_parameters>(records), layer_count = (nuint)records.Length,
                   fields = (void**)pins.Of<nint>(chains.Map(chain => (nint)pins.Of(chain.Bytes)).ToArray()), field_count = (nuint)chains.Count,
               }, extent, ((uint)imaging_layers_role.picture, destination),
                   ((uint)imaging_layers_role.ground, Some(ground)).Cons((toSeq(named) + chains.Bind(static chain => chain.Pictures))
                       .Map(static (picture, index) => ((uint)imaging_layers_role.laid + (uint)index, Some(picture)))))
               select drawn;

        metal_table_texture Number(MPSImage picture) => new() { handle = (ulong)System.Array.IndexOf(named, picture) + 1UL };
    }
}
