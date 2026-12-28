using System.ComponentModel;
using System.Numerics;
using System.Reflection;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Coverage(params Seq<CoverageLayer> Layers) {
    public static Coverage Whole { get; } = new();

    public static Coverage Highlights { get; } = new CoverageSource.Light(EdgeChannel.Luma, new LevelRange(Metering.Light(2d), float.PositiveInfinity));
    public static Coverage Shadows { get; } = new CoverageSource.Light(EdgeChannel.Luma, new LevelRange(float.NegativeInfinity, Metering.Light(-2d)));
    public static Coverage Peaks { get; } = CoverageSource.Peaks.Default;
    public static Coverage Sky { get; } = CoverageSource.Sky.Default;
    public static Coverage Far { get; } = CoverageSource.Distance.Default;
    public static Coverage Near { get; } = new(new CoverageLayer(CoverageSource.Distance.Default) { Inverted = true });
    public static Coverage Floor { get; } = CoverageSource.Facing.Default;
    public static Coverage Center { get; } = CoverageSource.Shape.Default;
    public static Coverage Edges { get; } = new(new CoverageLayer(CoverageSource.Shape.Default) { Inverted = true });
    public static Coverage Banks { get; } = new(
        CoverageSource.Ramp.Default,
        new CoverageLayer(CoverageSource.Clouds.Default) {
            Response = ResponseCurve.Validated([
                new UnitPoint(Fraction.Clamped(0.42f), Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.Half), new UnitPoint(Fraction.Clamped(0.58f), Fraction.MaxValue),
            ]).ThrowIfFail(),
        });
    public static Coverage Clusters { get; } = CoverageSource.Scattered.Default;

    public static Seq<(string Name, Coverage Place)> Named { get; } = toSeq(typeof(Coverage).GetProperties(BindingFlags.Public | BindingFlags.Static))
        .Choose(static property => property.GetValue(null) is Coverage place ? Some((property.Name, place)) : None)
        .Strict();

    public static implicit operator Coverage(CoverageSource source) => new([new CoverageLayer(source)]);

    public Coverage Edited(Func<CoverageLayer, bool> matches, Func<Option<CoverageLayer>, Option<CoverageLayer>> change, int occurrence = 0)
        => Layers.Map((layer, index) => (Layer: layer, Index: index)).Filter(row => matches(row.Layer)).At(occurrence).Match(
            Some: prior => new Coverage(Layers.Map((layer, index) => index == prior.Index ? change(Some(layer)) : Some(layer)).Somes().Strict()),
            None: () => new Coverage(Layers + change(None).ToSeq()));

    // --- [LOWERING]

    public EffectNeeds Needs => Layers.Fold(EffectNeeds.None, static (needs, layer) => needs + layer.Source.Needs);

    public Fin<Seq<Mask>> Masks(Picture input, EffectContext context) => Layers.Traverse(layer => layer.Mask(input, context)).As().Map(static masks => masks.Somes());

    internal Fin<Seq<Mask>> Masks(Picture input, EffectContext context, Varying<float> share)
        => from placement in Masks(input, context)
           from followed in share.Follows.Traverse(coverage => coverage.Masks(input, context)).As()
           let strength = followed.IfNone([])
           from combined in share.Least is 0f && (placement.IsEmpty || strength.ForAll(static mask => mask.Operation == MaskOperation.Multiply))
               ? placement + strength
               : Plane(strength, context.Extent).Map(plane => placement + plane.Map(matte => new Mask(MaskOperation.Multiply, MaskKey.Lightness(context.Working),
                   Some(share.Least is 0f ? matte : new Picture.Point(matte, new ColorTransform.Affine(
                       Matrix4x4.CreateScale(1f - share.Least) * Matrix4x4.CreateTranslation(new Vector3(share.Least))))), Inverted: false)).ToSeq())
           select combined;

    public Fin<Option<Picture>> Plane(Picture input, EffectContext context) => Masks(input, context).Bind(masks => Plane(masks, context.Extent));

    internal static Fin<Option<Picture>> Plane(Seq<Mask> masks, PixelExtent extent)
        => masks switch {
            [] => Option<Picture>.None,
            [{ Inverted: false, Matte: var matte } only] when only.Operation != MaskOperation.Subtract => matte,
            _ => Picture.Table([Vector4.One])
                .Map(texel => new Picture.Filtered(texel, new ImageFilter.Scale(extent, Sampling.Nearest)))
                .Map(full => Some<Picture>(new Picture.Masked(full, masks))),
        };
}

public sealed record CoverageLayer(CoverageSource Source) {
    private static readonly uint s_stream = HashSeed.Named("mask");

    [Description("How this layer joins the layers above it")] public MaskOperation Operation { get; init; } = MaskOperation.Multiply;
    public bool Inverted { get; init; }
    [Description("Curve the coverage passes through")] public ResponseCurve Response { get; init; } = ResponseCurve.Identity;

    public static implicit operator CoverageLayer(CoverageSource source) => new(source);

    public Fraction At(Fraction covered) => Inverted ? Response.At(covered).Complement : Response.At(covered);

    internal Fin<Option<Mask>> Mask(Picture input, EffectContext context)
        => from found in Source.Plane(input, context with { Stream = s_stream })
           from shaped in found.Traverse(plane => Response == ResponseCurve.Identity ? plane : Curve.Map(Picture (curve) => new Picture.Point(plane, curve))).As()
           select shaped.Map(plane => new Mask(Operation, MaskKey.Lightness(context.Working), Some(plane), Inverted));

    private Fin<ColorTransform.ChannelCurve> Curve
        => Lut1D.From(Fraction.Partition(257).Map(at => (float)Response.At(at)).Bind(static level => Seq(level, level, level)).ToArray(), Vector3.Zero, Vector3.One)
            .Map(static table => new ColorTransform.ChannelCurve(table));
}
