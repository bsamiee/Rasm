using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Xml;
using Rasm.Drafting;
using Rasm.RhinoCommon.Display.Drawing;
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

[SmartEnum]
public sealed partial class CaptureContent {
    public static readonly CaptureContent Background = new(static (settings, on) => settings.DrawBackground = on);
    public static readonly CaptureContent Grid = new(static (settings, on) => settings.DrawGrid = on);
    public static readonly CaptureContent Axis = new(static (settings, on) => settings.DrawAxis = on);
    public static readonly CaptureContent LockedObjects = new(static (settings, on) => settings.DrawLockedObjects = on);
    public static readonly CaptureContent Margins = new(static (settings, on) => settings.DrawMargins = on);
    public static readonly CaptureContent SelectedObjectsOnly = new(static (settings, on) => settings.DrawSelectedObjectsOnly = on);
    public static readonly CaptureContent ClippingPlanes = new(static (settings, on) => settings.DrawClippingPlanes = on);
    public static readonly CaptureContent Lights = new(static (settings, on) => settings.DrawLights = on);
    public static readonly CaptureContent BackgroundBitmap = new(static (settings, on) => settings.DrawBackgroundBitmap = on);
    public static readonly CaptureContent Wallpaper = new(static (settings, on) => settings.DrawWallpaper = on);

    [UseDelegateFromConstructor]
    internal partial void Draw(ViewCaptureSettings settings, bool on);
}

public closed record CaptureArea {
    public sealed record View : CaptureArea;

    public sealed record Extents : CaptureArea;

    public sealed record Screen(Point2d First, Point2d Second) : CaptureArea;

    public sealed record Pixels(Rectangle Window, Size Preview) : CaptureArea;

    public sealed record World(Point3d First, Point3d Second) : CaptureArea;
}

public sealed record CaptureRequest(double Density, params Seq<Step<ViewCaptureSettings>> Steps) {
    public Option<Size> Media { get; init; }

    // --- [STEPS]

    public static Step<ViewCaptureSettings> Area(CaptureArea area)
        => Step.Write<ViewCaptureSettings>(settings => area switch {
            CaptureArea.View => IO.lift(() => { settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.View; }),
            CaptureArea.Extents => IO.lift(() => { settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Extents; }),
            CaptureArea.Screen screen => IO.lift(() => {
                settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Window;
                settings.SetWindowRect(screen.First, screen.Second);
            }),
            CaptureArea.Pixels pixels => IO.lift(() => PlaceWindow(settings, pixels)),
            CaptureArea.World world => IO.lift(() => {
                settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Window;
                settings.SetWindowRect(world.First, world.Second);
            }),
        });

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

    public static Step<ViewCaptureSettings> Linework(
        Option<bool> displayWidths = default, Option<bool> pageUnits = default, Option<bool> printWidths = default, Option<bool> matchPattern = default)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => {
            displayWidths.Iter(value => settings.ApplyDisplayModeThicknessScales = value);
            pageUnits.Iter(value => settings.LinetypeWidthUnitsArePageLengths = value);
            printWidths.Iter(value => settings.UsePrintWidths = value);
            matchPattern.Iter(value => settings.MatchLinetypePatternDefinition = value);
        }));

    public static Step<ViewCaptureSettings> Shown(params Seq<CaptureContent> content)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => toSeq(CaptureContent.Items).Iter(item => item.Draw(settings, content.Exists(held => held == item)))));

    private static double Millimeters(UnitsNet.Length length) => length.Millimeters.ToDouble();

    private static Fin<Unit> PlaceWindow(ViewCaptureSettings settings, CaptureArea.Pixels pixels) {
        RhinoViewport? viewport = settings.GetViewport();
        using ViewportInfo? projection = viewport is null ? null : new ViewportInfo(viewport);
        Rectangle port = projection?.GetScreenPort() ?? Rectangle.Empty;
        return Fault.Unless(Viewports.Fits(pixels.Window, pixels.Preview) && port is { Width: > 0, Height: > 0 },
            RhinoReason.OutOfRange, (pixels, port)).Map(_ => {
                settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Window;
                settings.SetWindowRect(At(pixels.Window.Left, pixels.Window.Top), At(pixels.Window.Right, pixels.Window.Bottom));
                return unit;
            });

        Point2d At(int x, int y)
            => new(port.X + (double)x * port.Width / pixels.Preview.Width, port.Y + (double)y * port.Height / pixels.Preview.Height);
    }

    // --- [SETTINGS]

    internal static Fin<Size> Pixels(double width, double height, double density, MidpointRounding rounding) {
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

public closed record CaptureDestination {
    public sealed record Files(FileOutput Output) : CaptureDestination;

    public sealed record Streams(Func<int, IO<Stream>> Open) : CaptureDestination;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Captures {

    internal static Fin<T> Pixels<T>(object source, Func<PixelView, T> read, NativeEntry<rhino_rows> capture, params ReadOnlySpan<object?> held)
        => Native.Rows<rhino_pixels, Fin<T>>(source, pixels => PixelView.Read(pixels, read), capture, held)
            .Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, source))).Bind(identity);

    internal static unsafe Fin<T> Image<T>(object source, ViewInfo view, rhino_view_capture request, Func<rhino_view_image, Fin<T>> read, DisplayModeDescription? draft = null)
        => Native.Rows<rhino_view_image, Fin<T>>(source, read, rows => {
            rhino_view_capture capture = request with { view = Viewed(view), draft = draft is null ? null : (DisplayAttrsMgrListDesc*)ModeStore.Pointer(draft) };
            return HostNative.rhino_view_capture_read(&capture, *rows);
        }, view, draft).Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, source))).Bind(identity);

    public static unsafe rhino_render_view Viewed(ViewInfo view)
        => new() {
            viewport = (ON_Viewport*)Interop.NativeNonConstPointer(view.Viewport),
            blur = (rhino_focal_blur)view.FocalBlurMode,
            blur_distance = view.FocalBlurDistance,
            blur_aperture = view.FocalBlurAperture,
            blur_jitter = view.FocalBlurJitter,
            blur_samples = view.FocalBlurSampleCount,
        };

    public static IO<Seq<(OutputName Name, FilePath Path)>> Save(RhinoDoc doc, CaptureOutput output, CaptureDestination destination)
        => Planned(doc, output).Bind(planned => destination switch {
            CaptureDestination.Files { Output: var files } =>
                from names in IO.lift(files.Names(planned.Extension, planned.Items.Count))
                from rows in files.Resolve(doc, names)
                from published in (rows, planned.Items) switch {
                    ([var single], [var item]) => Publish(item, single.Path, planned.Extension, files.Mode, Durability.ContentAndDirectory),
                    _ => rows.Zip(planned.Items)
                        .MapM(pair => Staged(pair.Second, planned.Extension, pair.First.Path.Folder, Durability.Content)
                            .Map(path => (Staged: path, Target: pair.First.Path)))
                        .Bind(staged => FilePublication.Together(staged, files.Mode)),
                }
                select rows,
            CaptureDestination.Streams { Open: var open } => planned.Items.Map((item, index) =>
                open(index).Using(stream => Streamed(item, planned.Extension, stream)))
                    .IterM(identity).Map(static _ => Seq<(OutputName Name, FilePath Path)>()),
        }).Bracket();

    public static IO<Unit> Save(RhinoDoc doc, PictureSource source, FilePath file)
        => (from extension in IO.lift(file.Extension.ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            from planned in Planned(doc, new CaptureOutput.Pictures(IterableNE.singleton(source), extension))
            from written in planned.Items switch {
                [var item] => Publish(item, file, extension, FileWriteMode.Overwrite, Durability.ContentAndDirectory),
                var many => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, many.Count)),
            }
            select written).Bracket();

    public static IO<Seq<T>> Each<T>(RhinoDoc doc, PictureSource source, Func<Bitmap, Option<double>, IO<T>> body)
        => source.Shots(doc).Bind(shots => shots.MapM(shot => shot.Bind(taken => body(taken.Bitmap, taken.Density)).Bracket())).Bracket();

    private static IO<(FileExtension Extension, Seq<Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>> Items)> Planned(RhinoDoc doc, CaptureOutput output)
        => output switch {
            CaptureOutput.Pdf pdf => IO.pure((FileExtension.Create(".pdf"), Seq(Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream =>
                PdfSource.Written(doc, pdf, stream))))),
            CaptureOutput.Svg svg => Paged(doc, svg.Pages).Map(pages => (FileExtension.Create(".svg"),
                pages.Map(page => Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream =>
                    page.Drawn(Drawing, svg.Text).Bind(xml => IO.lift(() => xml.Save(stream))))))),
            CaptureOutput.Pictures pictures =>
                from encode in IO.lift(pictures.Encoder)
                from shots in pictures.Sources.MapM(source => source.Shots(doc))
                select (pictures.Extension, shots.Flatten().Map(shot =>
                    Left<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(stream => shot.Bind(taken => encode(taken.Bitmap, taken.Density, stream))))),
            CaptureOutput.Video video => IO.pure((video.Extension,
                Seq(Right<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>>(staged => video.Source.Recorded(doc, staged, video.Settings))))),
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

    private static IO<Unit> Streamed(Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>> item, FileExtension extension, Stream stream)
        => item.Match(
            Left: encode => encode(stream),
            Right: _ => IO.lift(static () => FolderPath.From(Path.GetTempPath()))
                .Bind(temp => Staged(item, extension, temp, Durability.Atomic)
                    .Bind(path => IO.lift(() => File.OpenRead(path.To()))
                        .Using(source => IO.liftAsync(env => source.CopyToAsync(stream, env.Token).ToUnit()))))
                .Bracket());

    private static IO<FilePath> Staged(Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>> item, FileExtension extension, FolderPath folder,
        Durability durability)
        => from path in use(() => folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), extension],
               static path => IO.lift(() => File.Delete(path.To()))
                   | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => unitIO))
           from written in Publish(item, path, extension, FileWriteMode.CreateNew, durability).Bracket()
           select path;

    private static IO<Unit> Publish(Either<Func<Stream, IO<Unit>>, Func<FilePath, IO<Unit>>> item, FilePath path, FileExtension extension,
        FileWriteMode mode, Durability durability)
        => item.Match(
            Left: encode => FilePublication.Write(path, encode, mode, durability),
            Right: write => FilePublication.WritePath(path, write, mode, durability, Some(extension)));

    private static IO<Seq<PrintedPage>> Paged(RhinoDoc doc, IterableNE<PageSource> pages) => pages.MapM(page => page.Pages(doc)).Map(static planned => planned.Flatten());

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
