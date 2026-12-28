using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record ColorOffset : IEffect<ColorOffset> {
    [Description("Blur of a distant point. With a measured lens this limits the blur its focus gives")]
    public ShortSideLength Radius { get; init; } = Defocus.Portrait.Radius.Value;
    [Description("Distance where the colors meet. Uses the focus of the lens or camera when omitted")]
    public Option<UnitsNet.Length> FocusDistance { get; init; }
    public Option<Lens> Lens { get; init; }
    [Description("Camera-space normal of the plane where the colors meet")]
    public Option<Vector3> FocusNormal { get; init; }
    [Description("Where the colors travel the full distance")]
    public Coverage Share { get; init; } = Coverage.Whole;

    private bool Focused => Focus is not 0f && (float)Radius is not 0f;
    private bool Moving => Trail != NodaTime.Duration.Zero;

    public bool Idle => (float)Limit is 0f || (!Focused && !Moving) || this is { OffsetsRed: 0f, OffsetsGreen: 0f, OffsetsBlue: 0f };

    public EffectNeeds Needs => Share.Needs + new EffectNeeds { Guides = Focused ? [PlaneRole.Depth] : [], Time = Moving, Shot = Moving };

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           where !Moving
           from share in Share.Reach(context)
           from pass in Separated(new Picture.Frame(), context).ToOption()
           from reach in reads(pass).ToOption()
           select reach + share;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Separated(input, context).Map(pass => Some<EffectResult>(context.Encoded(new Picture.Filtered(context.Decoded(input), pass))));

    private Fin<SeparatedColors> Separated(Picture input, EffectContext context)
        => from share in Share.Plane(input, context)
           from lens in Focused ? Blur(context) : Fin.Succ(Option<DefocusFilter>.None)
           from motion in Moving ? context.Since(input, context.Encoding).Map(static found => found.Map(static held => (held.Vectors, Span: -held.Seconds)))
               : Fin.Succ(Option<(Picture Vectors, float Span)>.None)
           select new SeparatedColors(this) { Blur = lens, Motion = motion, Share = share, Window = context.Window };

    private Fin<Option<DefocusFilter>> Blur(EffectContext context)
        => from depth in context.Required(PlaneRole.Depth)
           from camera in context.WholeView
           let focus = Lens.IsSome ? FocusDistance : FocusDistance || camera.Focus.Map(static held => held.Distance) || Some(LensFocus.Default.Distance)
           from lens in Bokeh.Depth(depth, new DefocusFilter(LensPupil.Round, 0d), camera, new VaryingNumber((float)Radius.Pixels(context.Canvas)), focus, Lens, FocusNormal)
           select lens.Map(held => held with { Window = context.Window });
}

[Description("Colors displaced in linear light by signed blur radii and motion over a span of seconds")]
public sealed record SeparatedColors(ColorOffset Settings) : ImageFilter {
    public Option<DefocusFilter> Blur { get; init; }
    public Option<(Picture Vectors, float Span)> Motion { get; init; }
    public Option<Picture> Share { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}
