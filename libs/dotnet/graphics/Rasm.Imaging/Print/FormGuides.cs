using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FormLead {
    public Option<Picture> Form { get; init; }

    public Option<Picture> Outlines { get; init; }

    public Option<(Picture Vectors, shading_motion_field Field, float Seconds)> Motion { get; init; }
}

public sealed record FormGuides : IDomains<FormGuides> {
    public static Seq<DomainRule<FormGuides>> Domains { get; } = [
        DomainRule.Of(static (FormGuides state) => state.Normals, static _ => EffectFiles.Picture),
    ];

    public Seq<LiquifyStroke> Strokes { get; init; }

    public bool Surface { get; init; }

    public Option<string> Normals { get; init; }

    public bool Outlines { get; init; }

    public bool Carried { get; init; }

    internal EffectNeeds Needs
        => new() {
            Guides = Surface || Outlines ? [PlaneRole.Depth] : [], OptionalGuides = Outlines ? [PlaneRole.ObjectId] : [], Images = Normals.ToSeq(), Time = Carried, Shot = Carried,
        };

    // --- [LEADING]

    internal Fin<PrintedSheet> Lead(PrintedSheet sheet, EffectContext context)
        => Read(sheet.Picture, ColorEncoding.LinearSrgb, 0f, context).Map(read => sheet with {
            Strokes = read.Form.Strokes,
            Positions = read.Form.Positions,
            Normals = read.Form.Normals,
            Outlines = read.Form.Outlines,
            Motion = read.Motion,
        });

    internal Fin<FormLead> Led(Picture seen, ColorEncoding encoding, float smoothing, EffectContext context)
        => Read(seen, encoding, smoothing, context).Map(read => new FormLead {
            Form = Strokes.IsEmpty && !Surface && Normals.IsNone ? None : Some(context.Generated(read.Form)), Outlines = read.Form.Outlines, Motion = read.Motion,
        });

    private Fin<(Printing.Form Form, Option<(Picture Vectors, shading_motion_field Field, float Seconds)> Motion)> Read(Picture seen, ColorEncoding encoding, float smoothing, EffectContext context)
        => from normals in Normals.Traverse(context.Image).As()
           from surface in Surface ? context.Surface.Map(static held => Some(held.Positions)) : Option<Picture>.None
           from outlines in Outlines ? Parted(context).Map(Some) : Option<Picture>.None
           from motion in Carried ? context.Since(seen, encoding) : Option<(Picture Vectors, shading_motion_field Field, float Seconds)>.None
           from strokes in Strokes.Traverse(stroke => Within(stroke, context)).As()
           select (new Printing.Form(seen, smoothing) {
               Strokes = strokes.Strict(), Positions = surface, Normals = normals.Map(frame => Laid(frame, context)), Outlines = outlines,
           }, motion);

    private static Fin<Picture> Parted(EffectContext context)
        => from depth in context.Required(PlaneRole.Depth)
           from camera in context.View
           let line = new ContourLine(new Vector4(1f, 1f, 0f, 1f), new VaryingNumber(2f), [
               (new ContourMarks.Silhouette(GeometryOutline.Default.Step), depth), .. context.Guide(PlaneRole.ObjectId).Map(static things => ((ContourMarks)new ContourMarks.Identity(), things)).ToSeq(),
           ])
           select (Picture)new Picture.Filtered(depth, new Outlines(line) { Depth = Some(depth), Lens = Some(camera.Lens) });

    // --- [PLACES]

    internal static Picture Whole(PixelFrame frame, EffectContext context)
        => frame.Extent == context.Canvas ? Picture.Of(frame) : new Picture.Filtered(Picture.Of(frame), new ImageFilter.Scale(context.Canvas, Resampling.Linear));

    internal static Picture Laid(PixelFrame frame, EffectContext context) {
        Picture whole = Whole(frame, context);
        return context.Window.Map(held => new Rectangle(held.Origin, new Size(context.Extent.Width, context.Extent.Height)))
            .Fold(whole, static (picture, window) => new Picture.Filtered(picture, new ImageFilter.Crop(window)));
    }

    private static Fin<LiquifyStroke> Within(LiquifyStroke stroke, EffectContext context)
        => context.Window.Match<Fin<LiquifyStroke>>(
            Some: window => ShortSideLength.Of(stroke.Radius.Pixels(window.Extent), context.Extent).Map(radius => stroke with {
                Center = (window.Extent.Point(stroke.Center) - new Vector2(window.Origin.X, window.Origin.Y)) / new Vector2(context.Extent.Width, context.Extent.Height),
                Travel = stroke.Travel * ((float)window.Extent.ShortSide / context.Extent.ShortSide),
                Radius = radius,
            }),
            None: () => stroke);
}
