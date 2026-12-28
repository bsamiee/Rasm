using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What the rows of a screen run along. Strokes lead, then the surface, then the normal map, and the picture itself leads everywhere else")]
public sealed record FormGuides : IDomains<FormGuides> {
    public static Seq<DomainRule<FormGuides>> Domains { get; } = [
        DomainRule.Of(static (FormGuides state) => state.Normals, static _ => EffectFiles.Picture),
    ];

    [Description("Strokes drawn along the form. One that went farther leads farther around it")]
    public Seq<BrushStroke> Strokes { get; init; }

    [Description("Follows how the surfaces in the view bend")]
    public bool Surface { get; init; }

    [Description("Normal map of what the whole picture shows")]
    public Option<string> Normals { get; init; }

    internal EffectNeeds Needs => new() { Guides = Surface ? [PlaneRole.Depth] : [], Images = Normals.ToSeq() };

    internal Fin<PrintedSheet> Lead(PrintedSheet sheet, EffectContext context)
        => Read(context).Map(read => sheet with { Strokes = read.Strokes, Positions = read.Positions, Normals = read.Normals });

    [Description("Directions the rows of a drawing run along, averaged over the pixels stated, with the picture itself where nothing else leads")]
    internal Fin<Picture> Measured(Picture input, float smoothing, EffectContext context)
        => Read(context).Map(Picture (read) => new Picture.Generated(context.Extent, new Printing.Form(
            read.Strokes, read.Positions.Map(static held => (Kind: Structure_source.positions, Picture: held)).ToSeq() + (read.Normals.ToSeq() + Seq(input)).Map(static held => (Kind: Structure_source.picture, Picture: held)), smoothing)));

    private Fin<(Seq<BrushStroke> Strokes, Option<Picture> Positions, Option<Picture> Normals)> Read(EffectContext context)
        => from normals in Normals.Traverse(context.Image).As()
           from surface in Surface ? context.Surface.Map(static held => Some(held.Positions)) : Fin.Succ(Option<Picture>.None)
           select (Strokes.Map(stroke => Within(stroke, context)).Strict(), surface, normals.Map(frame => Laid(frame, context)));

    internal static Picture Whole(PixelFrame frame, EffectContext context)
        => frame.Extent == context.Canvas ? Picture.Of(frame) : new Picture.Filtered(Picture.Of(frame), new ImageFilter.Scale(context.Canvas, Sampling.Linear));

    internal static Picture Laid(PixelFrame frame, EffectContext context) {
        Picture whole = Whole(frame, context);
        return context.Window.Map(held => new Rectangle(held.Origin, new Size(context.Extent.Width, context.Extent.Height)))
            .Fold(whole, static (picture, window) => new Picture.Filtered(picture, new ImageFilter.Crop(window)));
    }

    private static BrushStroke Within(BrushStroke stroke, EffectContext context)
        => context.Window.Fold(stroke, (held, window) => {
            float sides = (float)window.Extent.ShortSide / context.Extent.ShortSide;
            return held with {
                Center = (window.Extent.Point(held.Center) - new Vector2(window.Origin.X, window.Origin.Y)) / new Vector2(context.Extent.Width, context.Extent.Height),
                Travel = held.Travel * sides,
                Radius = ShortSideLength.Create((float)held.Radius * sides),
            };
        });
}
