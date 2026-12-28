using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pictures that lead rows, strokes and dots")]
public sealed record FormLead {
    [Description("Directions to follow, as Printing.Form measures them. Those of the picture itself without them")]
    public Option<Picture> Form { get; init; }

    [Description("Near side of every outline in red and its far side in green, both on a drawn line. Nothing passes")]
    public Option<Picture> Outlines { get; init; }

    [Description("Vectors that carry what the frame before held, how they read, and the seconds since that frame. Without them every frame is laid anew")]
    public Option<(Picture Vectors, motion_field Field, float Seconds)> Motion { get; init; }
}

[Description("What rows, strokes and dots follow. Drawn strokes lead, then the surface, then the normal map, and the picture itself leads everywhere else")]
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

    [Description("Ends rows and strokes where one surface stands in front of another and where one thing meets the next, so none runs from a sleeve onto the coat behind it")]
    public bool Outlines { get; init; }

    [Description("Keeps rows, strokes and dots on what moves in a shot, in place of laying every frame anew")]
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

    [Description("What leads the marks of a drawing over a picture. Directions are averaged over the pixels stated, and left to the drawing where the picture alone shows them")]
    internal Fin<FormLead> Led(Picture seen, ColorEncoding encoding, float smoothing, EffectContext context)
        => Read(seen, encoding, smoothing, context).Map(read => new FormLead {
            Form = Strokes.IsEmpty && !Surface && Normals.IsNone ? None : Some(context.Field(read.Form)), Outlines = read.Form.Outlines, Motion = read.Motion,
        });

    private Fin<(Printing.Form Form, Option<(Picture Vectors, motion_field Field, float Seconds)> Motion)> Read(Picture seen, ColorEncoding encoding, float smoothing, EffectContext context)
        => from normals in Normals.Traverse(context.Image).As()
           from surface in Surface ? context.Surface.Map(static held => Some(held.Positions)) : Fin.Succ(Option<Picture>.None)
           from outlines in Outlines ? Parted(context).Map(Some) : Fin.Succ(Option<Picture>.None)
           select (new Printing.Form(seen, smoothing) {
               Strokes = Strokes.Map(stroke => Within(stroke, context)).Strict(), Positions = surface, Normals = normals.Map(frame => Laid(frame, context)), Outlines = outlines,
           }, Moved(seen, encoding, context));

    private static Fin<Picture> Parted(EffectContext context)
        => from depth in context.Required(PlaneRole.Depth)
           from camera in context.View
           let line = new ContourLine(new Vector4(1f, 1f, 0f, 1f), new VaryingNumber(2f), [
               (new ContourMarks.Silhouette(GeometryOutline.Default.Step), depth), .. context.Guide(PlaneRole.ObjectId).Map(static things => ((ContourMarks)new ContourMarks.Identity(), things)).ToSeq(),
           ])
           select (Picture)new Picture.Filtered(depth, new ImageFilter.Outlines(line) { Depth = Some(depth), Lens = Some(camera.Lens) });

    private Option<(Picture Vectors, motion_field Field, float Seconds)> Moved(Picture seen, ColorEncoding encoding, EffectContext context)
        => from shot in context.Shot.Filter(_ => Carried && context.Time.IsSome)
           let before = context.Ahead(context.Number - 1, None).Map(held => held.Input.Converted(held.Context.Encoding, encoding)).IfFail(seen)
           let seconds = (float)(1d / shot.Rate)
           select (context.Field(new Reprojection.Flow(seen, before, FlowSettings.Default)), ShadingTypes.motion_field_displacement(-seconds), seconds);

    // --- [PLACES]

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
