using System.ComponentModel;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Xml;
using Rasm.Drafting;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Rhino's settings of one capture, at a density in dots per inch. Any member of ViewCaptureSettings is a step (`Step.Set`), and those here take typed lengths or work out their numbers")]
public sealed record CaptureRequest(double Density, params Seq<Step<ViewCaptureSettings>> Steps) {
    public Option<Size> Media { get; init; }

    // --- [STEPS]

    [Description("Captures the part of the view a window covers in a picture of it at another size")]
    public static Step<ViewCaptureSettings> Window(Rectangle window, Size preview) => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => Framed(settings, window, preview)));

    public static Step<ViewCaptureSettings> Margins(PrinterMargins inset)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() =>
            Fault.Unless(settings.SetMargins(UnitSystem.Millimeters,
                Millimeters(inset.Left), Millimeters(inset.Top), Millimeters(inset.Right), Millimeters(inset.Bottom)), RhinoReason.Declined, inset)
                .Bind(_ => Fault.Unless(Viewports.Fits(settings.CropRectangle, settings.MediaSize), RhinoReason.OutOfRange, inset))));

    public static Step<ViewCaptureSettings> Offset(ViewCaptureSettings.AnchorLocation anchor, bool fromMargin, UnitsNet.Length x, UnitsNet.Length y)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => {
            settings.OffsetAnchor = anchor;
            settings.SetOffset(UnitSystem.Millimeters, fromMargin, Millimeters(x), Millimeters(y));
        }));

    public static Step<ViewCaptureSettings> Scaled(Option<DrawingScale> scale)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => scale.Match(
            Some: held => settings.SetModelScaleToValue(Millimeters(held.ToModel(UnitsNet.Length.FromMillimeters(1)))),
            None: () => settings.SetModelScaleToFit(promptOnChange: false))));

    private static double Millimeters(UnitsNet.Length length) => length.Millimeters.ToDouble();

    private static Fin<Unit> Framed(ViewCaptureSettings settings, Rectangle window, Size preview) {
        RhinoViewport? viewport = settings.GetViewport();
        using ViewportInfo? projection = viewport is null ? null : new ViewportInfo(viewport);
        Rectangle port = projection?.GetScreenPort() ?? Rectangle.Empty;
        return Fault.Unless(Viewports.Fits(window, preview) && port is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (window, preview, port)).Map(_ => {
            settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Window;
            settings.SetWindowRect(At(window.Left, window.Top), At(window.Right, window.Bottom));
            return unit;
        });

        Point2d At(int x, int y) => new(port.X + (double)x * port.Width / preview.Width, port.Y + (double)y * port.Height / preview.Height);
    }

    // --- [SETTINGS]

    [Description("Pixels a rectangle takes at a density, both in one unit of length")]
    public static Fin<Size> Pixels(double width, double height, double density, MidpointRounding rounding) {
        double across = double.Round(width * density, rounding);
        double down = double.Round(height * density, rounding);
        return Fault.Unless(density is > 0d and < double.PositiveInfinity && across is > 0d and <= int.MaxValue && down is > 0d and <= int.MaxValue,
            RhinoReason.OutOfRange, (width, height, density)).Map(_ => new Size(int.CreateChecked(across), int.CreateChecked(down)));
    }

    private Option<RhinoPageView> Layout(ViewportRef row)
        => row.View is RhinoPageView page && Media.IsNone && row.Viewport.ViewportType is ViewportType.PageViewMainViewport
            && row.Viewport.ParentView is not null
            ? Some(page) : None;

    internal IO<ViewCaptureSettings> Settings(ViewportRef row)
        => IO.lift(Fault.Unless(Density is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Density))
            .Bind(_ => Scopes.Transfer(() => Layout(row).Match(
                    Some: layout => new ViewCaptureSettings(layout, Density),
                    None: () => new ViewCaptureSettings(row.View, Media.IfNone(() => row.Viewport.Size), Density)),
                settings =>
                    from free in IO.lift(() => row.Viewport.ParentView is null)
                    from bound in when(free || row.Viewport.ViewportType is ViewportType.DetailViewport, IO.lift(() => settings.SetViewport(row.Viewport))).As()
                    from owned in when(free, IO.lift(() => { settings.Document = row.View.Document; })).As()
                    from applied in EditStage.InPlace<ViewCaptureSettings>().Apply(settings, Steps)
                    from valid in IO.lift(Fault.Unless(applied.IsValid && applied.MediaSize is { Width: > 0, Height: > 0 },
                        RhinoReason.Invalid, (applied.MediaSize, applied.Resolution)))
                    select applied)).OnMainThread;
}

public closed record PageSource {
    public sealed record Views(ViewportSet Set, CaptureRequest Request, Option<ViewportType> Kind = default) : PageSource;

    public sealed record Named(string Name, ViewportTarget Viewport, CaptureRequest Request) : PageSource;

    public sealed record Sheet(ViewportTarget Page, PagePrint Print, params Seq<Step<ViewCaptureSettings>> Steps) : PageSource;

    internal IO<Seq<PrintedPage>> Pages(RhinoDoc doc)
        => (this switch {
            Views { Set: var set, Request: var request, Kind: var kind } => Viewports.Resolve(doc, set)
                .Bind(rows => rows.Filter(row => kind.ForAll(held => row.Viewport.ViewportType == held)).MapM(row => Page(doc, row, request.Settings(row)))),
            Named { Name: var name, Viewport: var viewport, Request: var request } =>
                from row in Viewports.Resolve(doc, viewport)
                from index in NamedViews.Find(doc, name)
                from page in Page(doc, row, Projected(doc, row, index, request))
                select Seq(page),
            Sheet { Page: var target, Print: var print, Steps: var steps } =>
                from row in Viewports.Resolve(doc, target)
                from view in IO.lift(Conversions.Cast<RhinoPageView>(row.View, target))
                from extent in Layouts.Extent(view)
                let tolerance = Quantities.From(doc.PageAbsoluteTolerance, doc.PageUnits)
                from current in IO.lift(Fault.Unless(extent.Width.Equals(print.Page.Width, tolerance) && extent.Height.Equals(print.Page.Height, tolerance),
                    RhinoReason.Mismatched, (extent, print.Page)))
                from page in Page(doc, row, print.Request(steps).Settings(row))
                select Seq(page with { Placed = Some((view, print)) }),
        }).OnMainThread;

    private static IO<PrintedPage> Page(RhinoDoc doc, ViewportRef row, IO<ViewCaptureSettings> settings)
        => IO.lift(() => row.View is RhinoPageView page
                ? toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                    SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, HiddenObjects = true, LockedObjects = true,
                })).Head
                : None)
            .Map(owner => new PrintedPage(settings, text => FieldText.Format(doc, text, obj: owner, topParent: owner)));

    private static IO<ViewCaptureSettings> Projected(RhinoDoc doc, ViewportRef row, int index, CaptureRequest request)
        => (from stored in use(Calls.Of(() => doc.NamedViews[index]))
            from free in use(() => new ViewportRef(row.View, new RhinoViewport(row.Viewport)))
            from restored in NamedViews.Applied(doc, index, stored, free.Viewport, new RestorePacing.Immediate())
            from settings in request.Settings(free)
            select settings).Bracket().OnMainThread;
}

internal sealed record PrintedPage(IO<ViewCaptureSettings> Settings, Func<string, IO<string>> Format) {
    internal Option<(RhinoPageView View, PagePrint Print)> Placed { get; init; }

    internal Option<PagePrint> Print => Placed.Map(static placed => placed.Print);

    internal IO<T> Drawn<T>(Func<ViewCaptureSettings, IO<T>> draw, Option<PageText> text = default)
        => IO.env.Bind(scope =>
            from settings in use(Settings)
            from titled in text.Traverse(words => Titled(settings, words)).As()
            from drawn in Placed.Match(
                Some: placed => placed.Print.Held(placed.View, settings.DefaultPrintWidthMillimeters, draw(settings).Scoped(Some(scope))),
                None: () => draw(settings))
            select drawn);

    private IO<Unit> Titled(ViewCaptureSettings settings, PageText text)
        => from header in text.Header.Traverse(words => Format(words)).As()
           from footer in text.Footer.Traverse(words => Format(words)).As()
           from written in IO.lift(() => ignore((settings.HeaderText, settings.FooterText) = (Conversions.Unset(header), Conversions.Unset(footer))))
           select written;
}

public closed record CaptureOutput {
    public sealed record Pdf(IterableNE<PdfSource> Pages, PageText Text) : CaptureOutput {
        public bool Layers { get; init; }
    }

    public sealed record Svg(IterableNE<PageSource> Pages, PageText Text) : CaptureOutput;

    public sealed record Pictures(IterableNE<PictureSource> Sources, FileExtension Extension) : CaptureOutput {
        private static readonly FrozenDictionary<FileExtension, ImageFormat> s_formats = new (string Extension, ImageFormat Format)[] {
            (".png", ImageFormat.Png), (".jpg", ImageFormat.Jpeg), (".jpeg", ImageFormat.Jpeg), (".tif", ImageFormat.Tiff), (".tiff", ImageFormat.Tiff), (".bmp", ImageFormat.Bmp),
        }.ToFrozenDictionary(static row => FileExtension.Create(row.Extension), static row => row.Format);

        public Option<Func<Bitmap, Option<double>, Stream, IO<Unit>>> Encode { get; init; }

        internal Fin<Func<Bitmap, Option<double>, Stream, IO<Unit>>> Encoder
            => Encode.Match(
                Some: static stated => Fin.Succ(stated),
                None: () => s_formats.TryGetValue(Extension, out ImageFormat? format)
                    ? Fin.Succ<Func<Bitmap, Option<double>, Stream, IO<Unit>>>((bitmap, density, stream) => IO.lift(() => {
                        _ = density.Iter(dots => bitmap.SetResolution((float)dots, (float)dots));
                        bitmap.Save(stream, format);
                    }))
                    : Fault.Of(RhinoReason.Unsupported, Extension));
    }

    public sealed record Video(VideoSource Source, VideoSettings Settings, FileExtension Extension) : CaptureOutput;
}

[Description("Files named by one rule, or a stream opened for each capture in its order")]
public readonly union CaptureDestination(FileOutput, Func<int, IO<Stream>>);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Captures {

    // --- [VIEWS]

    internal static unsafe Fin<T> Image<T>(object subject, ViewInfo view, rhino_view_capture request, Func<rhino_view_image, Fin<T>> read, DisplayModeDescription? draft = null)
        => Native.Rows<rhino_view_image, Fin<T>>(subject, read, rows => {
            rhino_view_capture capture = Stated(view, request, draft);
            return HostNative.rhino_view_capture_read(&capture, *rows);
        }, view, draft).Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, subject))).Bind(identity);

    internal static unsafe IO<rhino_handle> Render(object subject, ViewInfo view, rhino_view_capture request, DisplayModeDescription? draft)
        => Native.Acquire(subject, (session, render) => {
            rhino_view_capture capture = Stated(view, request, draft);
            return HostNative.rhino_view_render_start(session, &capture, render);
        });

    internal static unsafe IO<Option<T>> Rendered<T>(object subject, rhino_handle render, rhino_view_layer layer, Func<rhino_view_image, Fin<T>> read)
        => (from images in use(() => RowReceiver.Of(subject, read))
            from called in Native.Call<byte>(subject, (session, _) => HostNative.rhino_view_render_read(session, render, layer, images.Rows)).Try().Run().As()
            from found in IO.lift(images.Take(called).Found)
            from value in IO.lift(found.Traverse(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, subject)).Bind(identity)).As())
            select value).Bracket();

    private static unsafe rhino_view_capture Stated(ViewInfo view, rhino_view_capture request, DisplayModeDescription? draft)
        => request with { view = Viewed(view), description = draft is null ? null : (DisplayAttrsMgrListDesc*)ModeStore.Pointer(draft) };

    private static unsafe rhino_render_view Viewed(ViewInfo view)
        => new() {
            viewport = (ON_Viewport*)Interop.NativeNonConstPointer(view.Viewport),
            blur = (rhino_focal_blur)view.FocalBlurMode,
            blur_distance = view.FocalBlurDistance,
            blur_aperture = view.FocalBlurAperture,
            blur_jitter = view.FocalBlurJitter,
            blur_samples = view.FocalBlurSampleCount,
        };

    // --- [SAVING]

    public static IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, CaptureOutput output, CaptureDestination destination)
        => Planned(doc, output).Bind(planned => destination switch {
            FileOutput files =>
                from names in IO.lift(files.Names(planned.Extension, planned.Items.Count))
                from rows in files.Resolve(doc, names)
                from published in FilePublication.Together(rows.Map(static row => row.Path).Zip(planned.Items), files.Mode)
                select rows,
            Func<int, IO<Stream>> open => planned.Items.Map((item, index) => open(index).Using(stream => Copied(item, planned.Extension, stream)))
                .IterM(identity).Map(static _ => Seq<(OutputName Name, FilePath Path)>()),
        }).Bracket();

    public static IO<Unit> Save(RhinoDoc doc, PictureSource source, FilePath file)
        => (from extension in IO.lift(file.Extension.ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            from planned in Planned(doc, new CaptureOutput.Pictures(IterableNE.singleton(source), extension))
            from single in IO.lift(Fault.Unless(planned.Items.Count is 1, RhinoReason.Mismatched, planned.Items.Count))
            from written in FilePublication.Together(Seq((Target: file, Source: planned.Items[0])), FileWriteMode.Overwrite)
            select written).Bracket();

    public static IO<Seq<T>> Each<T>(RhinoDoc doc, PictureSource source, Func<Bitmap, Option<double>, IO<T>> body)
        => source.Shots(doc).Bind(shots => shots.MapM(shot => shot.Bind(taken => body(taken.Bitmap, taken.Density)).Bracket())).Bracket();

    private static IO<(FileExtension Extension, Seq<BlobSource> Items)> Planned(RhinoDoc doc, CaptureOutput output)
        => output switch {
            CaptureOutput.Pdf pdf => IO.pure((FileExtension.Create(".pdf"), Seq<BlobSource>(new BlobSource.Writer(stream => PdfSource.Written(doc, pdf, stream))))),
            CaptureOutput.Svg svg => svg.Pages.MapM(page => page.Pages(doc)).Map(pages => (FileExtension.Create(".svg"), pages.Flatten().Map<BlobSource>(page =>
                new BlobSource.Writer(stream => page.Drawn(Drawing, svg.Text).Bind(xml => IO.lift(() => xml.Save(stream))).Bracket())))),
            CaptureOutput.Pictures pictures =>
                from encode in IO.lift(pictures.Encoder)
                from shots in pictures.Sources.MapM(source => source.Shots(doc))
                select (pictures.Extension, shots.Flatten().Map<BlobSource>(shot => new BlobSource.Writer(stream => shot.Bind(taken => encode(taken.Bitmap, taken.Density, stream)).Bracket()))),
            CaptureOutput.Video video => IO.pure((video.Extension,
                Seq<BlobSource>(new BlobSource.PathWriter(staged => video.Source.Recorded(doc, staged, video.Settings).Bracket(), Some(video.Extension))))),
        };

    private static IO<XmlDocument> Drawing(ViewCaptureSettings settings)
        => from drawn in Calls.Of(() => ViewCapture.CaptureToSvg(settings)).OnMainThread
           from root in IO.lift(() => Conversions.Required(drawn.DocumentElement))
           from sized in IO.lift(() => Seq((Side: "width", Dots: settings.MediaSize.Width), (Side: "height", Dots: settings.MediaSize.Height)).Iter(side =>
               root.SetAttribute(side.Side, string.Create(CultureInfo.InvariantCulture, $"{UnitsNet.Length.FromInches(side.Dots / settings.Resolution).DtpPoints.ToDouble()}pt"))))
           from ordered in IO.lift(() => toSeq(drawn.GetElementsByTagName("text").OfType<XmlElement>())
               .Filter(static words => words.InnerText.AsSpan().ContainsAnyInRange('\u0590', '\u08FF') || words.InnerText.AsSpan().ContainsAnyInRange('\uFB1D', '\uFEFC')).Strict()
               .Iter(static words => words.InnerText = $"\u202D{words.InnerText}\u202C"))
           select drawn;

    private static IO<Unit> Copied(BlobSource item, FileExtension extension, Stream stream)
        => item is BlobSource.Writer writer ? writer.Encode(stream) : (
            from staged in Scopes.Acquired(IO.lift(() => FolderPath.From(Path.GetTempPath()).Map(folder => folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), extension])),
                static path => IO.lift(() => File.Delete(path.To())))
            from written in FilePublication.Together(Seq((Target: staged, Source: item)), FileWriteMode.CreateNew, Durability.Atomic)
            from copied in IO.lift(() => File.OpenRead(staged.To())).Using(source => IO.liftAsync(scope => source.CopyToAsync(stream, scope.Token).ToUnit()))
            select copied).Bracket();

    // --- [CLEANING]

    public static IO<T> Clean<T>(RhinoDoc doc, ViewportSet views, IO<T> body)
        => (from rows in Viewports.Resolve(doc, views)
            from unselected in Preference.Shared(doc, typeof(Selection), Preference.Of(Selection.Read(doc), held => held.Select(doc, SelectionChange.Replaced)))
                .Held(Selection.Empty)
            from bare in rows.IterM(row => Seq(ViewportLook.Grid, ViewportLook.Axes, ViewportLook.ConstructionZAxis, ViewportLook.WorldAxes).IterM(look =>
                Preference.Shared(doc, (row.Id, look), look.Of(doc, row.Target)).Held(value: false)))
            from inactive in Viewports.Views(rows).Choose(static view => Optional(view as RhinoPageView)).IterM(page =>
                Preference.Shared(doc, page.RuntimeSerialNumber, Preference.Of(IO.lift(() => Conversions.Present(page.ActiveDetailId)), detail => Viewports.Activate(page, detail)))
                    .Held(None))
            from value in body
            select value).Bracket();
}
