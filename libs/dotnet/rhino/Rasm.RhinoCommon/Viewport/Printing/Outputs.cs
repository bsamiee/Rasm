using Rasm.Drafting;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using UnitsNet;

namespace Rasm.RhinoCommon.Viewport.Printing;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record PageSource {
    public sealed record ViewSet(ViewportSet Set, CaptureRequest Request, Option<ViewportType> Kind = default) : PageSource;

    public sealed record Named(string Name, ViewportTarget Viewport, CaptureRequest Request) : PageSource;
}

[RegularUnion]
public abstract partial record RasterSource {
    public sealed record Printed(PageSource Source) : RasterSource;

    public sealed record Screen(ViewportSet Set, ViewCapture Capture) : RasterSource;

    public sealed record Mode(ViewportSet Set, Guid Id, Option<System.Drawing.Size> Pixels, Seq<Action<DisplayPipelineAttributes>> Edits) : RasterSource;

    public sealed record Posed(ViewportTarget Viewport, Seq<CameraPose> Poses, Option<System.Drawing.Size> Pixels) : RasterSource;

    public sealed record Depth(ViewportTarget Viewport, Action<ZBufferCapture> Setup) : RasterSource;
}

[RegularUnion]
public abstract partial record PdfSource {
    public sealed record Captured(PageSource Source, Seq<PageMark> Marks) : PdfSource;

    public sealed record Blank(Sheet Sheet, int Density, Seq<PageMark> Marks) : PdfSource;
}

internal sealed record PrintedPage(IO<ViewCaptureSettings> Settings, Func<Seq<FieldRun>, IO<string>> Format) {
    internal IO<ViewCaptureSettings> Decorated(PageText text)
        => from settings in use(Settings)
           from texts in Products.Each(Seq(text.Header, text.Footer).Map(Format))
           from decorated in IO.lift(() => { (settings.HeaderText, settings.FooterText) = (texts[0], texts[1]); })
           select settings;
}

internal sealed record PdfPage(FilePdf Pdf, int Number, double Dpi, int Height, Func<Seq<FieldRun>, IO<string>> Format) {
    internal System.Drawing.PointF Placed((UnitsNet.Length X, UnitsNet.Length Y) point) => new(Dots(point.X), Height - Dots(point.Y));

    internal float Dots(UnitsNet.Length length) => (float)(length.Inches.ToDouble() * Dpi);

    internal IO<Unit> Draw(Seq<PageMark> marks) => marks.TraverseM(mark => mark.Draw(this)).As().Map(unit);
}

public sealed record PageMark {

    // --- [STATE]

    private PageMark(Func<PdfPage, IO<Unit>> draw) => Draw = draw;

    internal Func<PdfPage, IO<Unit>> Draw { get; }

    // --- [MARKS]

    public static PageMark Text(
        Seq<FieldRun> runs, (UnitsNet.Length X, UnitsNet.Length Y) anchor, UnitsNet.Length height, Font font, System.Drawing.Color fill, Option<(System.Drawing.Color Color, UnitsNet.Length Width)> outline, double rotation,
        TextHorizontalAlignment horizontal, TextVerticalAlignment vertical)
        => new(page =>
            from words in page.Format(runs)
            let at = page.Placed(anchor)
            let edge = outline.IfNone((System.Drawing.Color.Empty, UnitsNet.Length.Zero))
            from drawn in IO.lift(() => page.Pdf.DrawText(page.Number, words, at.X, at.Y, (float)height.DtpPoints.ToDouble(), font, fill, edge.Color,
                (float)edge.Width.DtpPoints.ToDouble(), (float)double.RadiansToDegrees(rotation), horizontal, vertical))
            select drawn);

    public static PageMark Line((UnitsNet.Length X, UnitsNet.Length Y) start, (UnitsNet.Length X, UnitsNet.Length Y) next, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> rest, Option<System.Drawing.Color> fill, System.Drawing.Color stroke, UnitsNet.Length width)
        => new(page => IO.lift(() => page.Pdf.DrawPolyline(page.Number, [.. start.Cons(next.Cons(rest)).Map(page.Placed)], Conversions.Unset(fill), stroke, page.Dots(width))));

    public static PageMark Image(System.Drawing.Bitmap bitmap, (UnitsNet.Length X, UnitsNet.Length Y) corner, (UnitsNet.Length Width, UnitsNet.Length Height) extent, double rotation)
        => new(page =>
            IO.pure(page.Placed((corner.X, corner.Y + extent.Height))).Bind(at => IO.lift(() => page.Pdf.DrawBitmap(page.Number, bitmap, at.X, at.Y, page.Dots(extent.Width), page.Dots(extent.Height), (float)double.RadiansToDegrees(rotation)))));
}

public sealed record PageText(Seq<FieldRun> Header, Seq<FieldRun> Footer);

public sealed record FileOutput(OutputFolder Folder, Stem Stem, bool Overwrite, Seq<NamePart> Scope, OutputVersioning Version) {
    public OutputConvention Convention { get; init; } = OutputConvention.Default;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Outputs {

    // --- [PAGES]

    private static IO<TValue> Planned<TSource, T, TValue>(RhinoDoc doc, IterableNE<TSource> sources, Func<RhinoDoc, TSource, IO<Seq<T>>> plan, Func<Seq<T>, IO<TValue>> body)
        => toSeq(sources).TraverseM(source => plan(doc, source)).As().Map(static planned => planned.Flatten()).Bind(body).Bracket();

    private static IO<Seq<PrintedPage>> Pages(RhinoDoc doc, PageSource source)
        => source.Switch(
            doc,
            viewSet: static (document, views) =>
                Viewports.Resolve(document, views.Set).Bind(rows => rows.Filter(row => views.Kind.ForAll(kind => row.Viewport.ViewportType == kind))
                    .TraverseM(row => Page(document, row, ViewCaptures.Settings(row, views.Request))).As()),
            named: static (document, named) =>
                from row in Viewports.Resolve(document, named.Viewport)
                from index in NamedViews.Find(document, named.Name)
                from page in Page(document, row, Projected(document, row, index, named))
                select Seq(page));

    private static IO<PrintedPage> Page(RhinoDoc doc, ViewportRef row, IO<ViewCaptureSettings> settings)
        => from found in Optional(row.View as RhinoPageView).Traverse(page => new ObjectTarget.Lookup(table => table.GetObjectList(
                new ObjectEnumeratorSettings { SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, HiddenObjects = true, LockedObjects = true }))
            .Objects(doc)).As()
           let owner = found.Bind(static objects => objects.Head)
           select new PrintedPage(settings, runs => FieldFormulas.Format(doc, FieldFormulas.Text(runs), obj: owner, topParent: owner));

    private static IO<ViewCaptureSettings> Projected(RhinoDoc doc, ViewportRef row, int index, PageSource.Named named)
        => from mode in use(Products.Of(() => row.Viewport.DisplayMode))
           from free in use(() => new ViewportRef(row.View, new RhinoViewport(), None))
           from framed in IO.lift(() => {
               free.Viewport.Size = named.Request.Media.IfNone(() => row.Viewport.Size);
               free.Viewport.DisplayMode = mode;
           })
           from restored in NamedViews.Applied(doc, index, free.Viewport, RestorePacing.Immediate)
           from settings in ViewCaptures.Settings(free, named.Request)
           select settings;

    // --- [SHOTS]

    private static IO<Seq<IO<(System.Drawing.Bitmap Bitmap, Option<double> Density)>>> Shots(RhinoDoc doc, RasterSource source)
        => source.Switch(
            doc,
            printed: static (document, printed) => Pages(document, printed.Source).Map(static pages => pages.Map(static page =>
                use(page.Settings).Bind(static settings => Captured(Products.Of(() => ViewCapture.CaptureToBitmap(settings)), settings.Resolution)))),
            screen: static (document, screen) => Views(document, screen.Set, view => Products.Of(() => screen.Capture.CaptureToBitmap(view))),
            mode: static (document, mode) => Views(document, mode.Set, view => Displayed(view, mode)),
            posed: static (document, posed) => IO.pure(posed.Poses.Map(pose => Captured(Viewports.With(document, posed.Viewport, row => Cameras.Within(
                row.Viewport, camera => IO.lift(() => Cameras.Pose(camera, pose)), Products.Of(() => row.View.CaptureToBitmap(posed.Pixels.IfNone(() => row.Viewport.Size)))))))),
            depth: static (document, depth) => IO.pure(Seq(Captured(Viewports.With(document, depth.Viewport, row => ZBuffer.Capture(row.Viewport, depth.Setup, static buffer => buffer.Grayscale))))));

    private static IO<(System.Drawing.Bitmap Bitmap, Option<double> Density)> Captured(IO<System.Drawing.Bitmap> capture, Option<double> density = default)
        => use(capture).Map(bitmap => (Bitmap: bitmap, Density: density));

    private static IO<System.Drawing.Bitmap> Displayed(RhinoView view, RasterSource.Mode mode)
        => DisplayModes.With(mode.Id, description =>
            IO.lift(() => mode.Edits.Iter(edit => edit(description.DisplayAttributes))).Bind(_ => Products.Of(() => view.CaptureToBitmap(mode.Pixels.IfNone(() => view.ActiveViewport.Size), description.DisplayAttributes))));

    private static IO<Seq<IO<(System.Drawing.Bitmap Bitmap, Option<double> Density)>>> Views(RhinoDoc doc, ViewportSet set, Func<RhinoView, IO<System.Drawing.Bitmap>> capture)
        => Viewports.Resolve(doc, set).Map(rows => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Map(view => Captured(capture(view))).Strict());

    // --- [DOCUMENTS]

    private static IO<Unit> Added(FilePdf pdf, PrintedPage page, PageText text, bool layers, Seq<PageMark> marks)
        => (from settings in page.Decorated(text)
            from number in IO.lift(() => {
                pdf.LayersAsOptionalContentGroups = layers && !settings.RasterMode;
                return pdf.AddPage(settings);
            })
            from drawn in new PdfPage(pdf, number, settings.Resolution, settings.MediaSize.Height, page.Format).Draw(marks)
            select drawn).Bracket();

    private static IO<Unit> Blank(RhinoDoc doc, FilePdf pdf, PdfSource.Blank blank)
        => from page in IO.lift(() => (Width: Pixels(blank.Sheet.Extent.Width, blank.Density), Height: Pixels(blank.Sheet.Extent.Height, blank.Density)))
           from number in IO.lift(() => pdf.AddPage(page.Width, page.Height, blank.Density))
           from drawn in new PdfPage(pdf, number, blank.Density, page.Height, runs => FieldFormulas.Format(doc, FieldFormulas.Text(runs))).Draw(blank.Marks)
           select drawn;

    private static int Pixels(UnitsNet.Length length, int density) => int.CreateChecked(double.Round(length.Inches.ToDouble() * density, MidpointRounding.ToEven));

    private static IO<FilePdf> Composed(RhinoDoc doc, IterableNE<PdfSource> sources, PageText text, bool layers)
        => from pdf in Products.Of(static () => FilePdf.Create())
           from added in toSeq(sources).TraverseM(source => source.Switch(
               (Doc: doc, Pdf: pdf, Text: text, Layers: layers),
               captured: static (state, captured) => Pages(state.Doc, captured.Source).Bind(pages =>
                   pages.TraverseM(page => Added(state.Pdf, page, state.Text, state.Layers, captured.Marks)).As().Map(unit)).Bracket(),
               blank: static (state, blank) => Blank(state.Doc, state.Pdf, blank))).As()
           select pdf;

    // --- [TARGETS]

    private static Fin<Seq<OutputName>> Names(int count, FileExtension extension, FileOutput output)
        => toSeq(Range(0, count)).Traverse(index => Conversions.Present(count > 1, index).Traverse(SequenceNumber.Validated).As()
            .Map(number => new OutputName(output.Scope, output.Version, [], number, extension))).As();

    private static IO<Seq<(OutputName Name, OutputPath Path)>> Written<T>(RhinoDoc doc, Seq<IO<T>> planned, FileExtension extension, FileOutput output, Func<T, Stream, IO<Unit>> encode)
        => from names in IO.lift(() => Names(planned.Count, extension, output))
           from rows in Destinations.Resolve(doc, output.Folder, output.Stem, output.Overwrite, output.Convention, names)
           from written in planned.Zip(rows).TraverseM(pair => pair.First.Bind(value =>
               FilePublication.Write(pair.Second.Path, output.Overwrite, stream => encode(value, stream))).Bracket()).As()
           select rows;

    public static IO<Seq<(OutputName Name, OutputPath Path)>> ToPdf(RhinoDoc doc, IterableNE<PdfSource> sources, PageText text, bool layers, FileOutput output)
        => Written(doc, Seq(Composed(doc, sources, text, layers)), FileExtension.Create(".pdf"), output, static (pdf, stream) => IO.lift(() => pdf.Write(stream)));

    public static IO<Unit> ToPdf(RhinoDoc doc, IterableNE<PdfSource> sources, PageText text, bool layers, Stream target)
        => Composed(doc, sources, text, layers).Bind(pdf => IO.lift(() => pdf.Write(target)));

    public static IO<Unit> ToPrinter(RhinoDoc doc, IterableNE<PageSource> sources, PageText text, string printer, int copies)
        => Planned(doc, sources, Pages, pages =>
            pages.TraverseM(page => page.Decorated(text)).As().Bind(settings =>
                Products.Accepted(() => ViewCapture.SendToPrinter(printer, [.. settings], copies))));

    public static IO<Seq<(OutputName Name, OutputPath Path)>> ToRasters(
        RhinoDoc doc, IterableNE<RasterSource> sources, FileExtension extension, Func<System.Drawing.Bitmap, Option<double>, Stream, IO<Unit>> encode, FileOutput output)
        => Planned(doc, sources, Shots, shots => Written(doc, shots, extension, output, (shot, stream) => encode(shot.Bitmap, shot.Density, stream)));

    public static IO<Seq<(OutputName Name, OutputPath Path)>> ToSvg(RhinoDoc doc, IterableNE<PageSource> sources, PageText text, FileOutput output)
        => Planned(doc, sources, Pages, pages => Written(doc, pages.Map(page => page.Decorated(text)), FileExtension.Create(".svg"), output, static (settings, stream) =>
            IO.lift(() => ViewCapture.CaptureToSvg(settings).Save(stream))));
}
