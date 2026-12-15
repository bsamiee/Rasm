using System.IO;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Media;
using Rhino;
using Rhino.Render;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Thumbnail {
    public sealed record Raster(SKImage Pixels) : Thumbnail;

    public sealed record Linework(LinetypePreview Lines, SKSize Extent) : Thumbnail;

    public sealed record Hatching(Seq<(Vector2 From, Vector2 To)> Lines, SKSize Extent) : Thumbnail;

    public sealed record Solid : Thumbnail;

    public ItemPicture Picture(Unicolour ink)
        => this switch {
            Raster { Pixels: var pixels } => new ItemPicture.Still(new ImageSource.Still(pixels)),
            Linework { Lines: var lines, Extent: var extent } => new ItemPicture.Live(this, size => Stroked(size, extent, lines.Dashes + lines.CurveShapes + lines.TextSurfaceShapes, ink)),
            Hatching { Lines: var lines, Extent: var extent } => new ItemPicture.Live(this, size => Stroked(size, extent, lines.Map(static line => Seq(line.From, line.To)), ink)),
            Solid => new ItemPicture.Live(this, size => Filled(size, ink)),
        };

    private static IO<SKImage> Stroked(SKSizeI size, SKSize extent, Seq<Seq<Vector2>> polylines, Unicolour ink)
        => (from surface in use(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height)))
            from paint in use(() => new SKPaint { ColorF = Inked(ink), IsAntialias = true, IsStroke = true })
            from path in use(static () => new SKPath())
            let target = SKRect.Create(size.Width, size.Height).AspectFit(extent)
            from traced in IO.lift(() => polylines.Iter(line => path.AddPoly([.. line.Map(static point => new SKPoint(point.X, point.Y))], close: false)))
            from placed in IO.lift(() => path.Transform(SKMatrix.CreateScaleTranslation(target.Width / extent.Width, target.Height / extent.Height, target.Left, target.Top)))
            from stroked in IO.lift(() => surface.Canvas.DrawPath(path, paint))
            select surface.Snapshot()).Bracket();

    private static IO<SKImage> Filled(SKSizeI size, Unicolour ink)
        => (from surface in use(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height)))
            from cleared in IO.lift(() => surface.Canvas.Clear(Inked(ink)))
            select surface.Snapshot()).Bracket();

    private static SKColorF Inked(Unicolour ink) => new((float)ink.Rgb.R, (float)ink.Rgb.G, (float)ink.Rgb.B, (float)ink.Alpha.A);
}

public sealed record ContentPicker(Bound<Picked<Guid>> Value, RenderContentKind Kinds) : View.Component {
    public Utilities.ContentChooserFlags Flags { get; init; }

    public override View Drawn(Context context) => Picked<Guid>.Drawn(Value, Chosen);

    public static Field<TState, Picked<Guid>> Of<TState>(Expression<Func<TState, Picked<Guid>>> member, RenderContentKind kinds) where TState : notnull
        => Row<TState>.Of(member) with {
            Control = new FieldForm<Picked<Guid>>.Drawn(bound => new ContentPicker(bound, kinds)),
            Face = static (_, picked) => new Item<Picked<Guid>>(picked.Name) { Picture = Some<ItemPicture>(new ItemPicture.Live(picked.Value, size => Icon(picked.Value, size))) },
        };

    private IO<Picked<Guid>> Chosen(RhinoDoc doc)
        => from chosen in IO.lift(() => Utilities.ShowContentChooser(
                   doc, Guid.Empty, Value.Value.Map(static picked => picked.Value).IfNone(Guid.Empty), Kinds, Flags, string.Empty, [], [], out Guid[] ids) switch {
                       Utilities.ShowContentChooserResults.None => FinFail<Guid>(Errors.Cancelled),
                       _ => toSeq(ids).Head.ToFin(Errors.Cancelled),
                   })
           from content in Products.Of(() => RenderContent.FromId(doc, chosen))
           select new Picked<Guid>(chosen, content.DisplayName);

    private static IO<SKImage> Icon(Guid id, SKSizeI size)
        => new DocumentSource.Active().Use(doc =>
            (from content in Products.Of(() => RenderContent.FromId(doc, id))
             from bitmap in use(IO.lift(() => Conversions.Present(
                 content.DynamicIcon(new System.Drawing.Size(size.Width, size.Height), out System.Drawing.Bitmap drawn, DynamicIconUsage.General), drawn)
                 .ToFin(Fault.Of(RhinoReason.Declined, id))))
             from encoded in use(static () => new MemoryStream())
             from saved in IO.lift(() => bitmap.Save(encoded, System.Drawing.Imaging.ImageFormat.Png))
             select SKImage.FromEncodedData(encoded.ToArray())).Bracket());
}
