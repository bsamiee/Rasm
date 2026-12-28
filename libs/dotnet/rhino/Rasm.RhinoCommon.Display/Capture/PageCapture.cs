using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Xml;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Pages;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Drawn over a page, in lengths from its lower left")]
public closed record PageMark {
    public sealed record Text(
        FieldText Content, (UnitsNet.Length X, UnitsNet.Length Y) Anchor, UnitsNet.Length Height, Rhino.DocObjects.Font Font, Color Fill,
        TextHorizontalAlignment Horizontal, TextVerticalAlignment Vertical) : PageMark {
        public Option<(Color Color, UnitsNet.Length Width)> Outline { get; init; }
        public double Rotation { get; init; }
    }

    public sealed record Line((UnitsNet.Length X, UnitsNet.Length Y) Start, (UnitsNet.Length X, UnitsNet.Length Y) Next, Color Stroke, UnitsNet.Length Width) : PageMark {
        public Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Rest { get; init; }
        public Option<Color> Fill { get; init; }

        internal PointF[] Points(PagePrint print, double dots) => [print.At(Start, dots), print.At(Next, dots), .. Rest.Map(place => print.At(place, dots))];
    }

    public sealed record Image(Bitmap Bitmap, (UnitsNet.Length X, UnitsNet.Length Y) Corner, (UnitsNet.Length Width, UnitsNet.Length Height) Extent) : PageMark {
        public double Rotation { get; init; }

        internal RectangleF Bounds(PagePrint print, double dots)
            => new(print.At((Corner.X, Corner.Y + Extent.Height), dots), new SizeF(print.Across(Extent.Width, dots), print.Up(Extent.Height, dots)));
    }
}

[Description("Layouts, details or views as pages with true lines, text and scale, or a blank sheet to mark. It goes to a PDF, an SVG, a printer or a picture")]
public sealed record PageCapture {
    private readonly Option<ViewportSet> _views;
    private readonly Option<PagePrint> _print;
    private readonly double _density;

    [Description("Each layout at its own size and each view at its size on screen, at this many dots per inch")]
    public PageCapture(ViewportSet views, double density) => (_views, _density) = (Some(views), density);

    [Description("Each layout or view on this paper")]
    public PageCapture(ViewportSet views, PagePrint print) => (_views, _print) = (Some(views), Some(print));

    [Description("A sheet with nothing but its marks")]
    public PageCapture(PagePrint print, params Seq<PageMark> marks) => (_print, Marks) = (Some(print), IO.pure(marks));

    public Option<ViewportType> Kind { get; init; }

    [Description("A saved view, shown in place of what the view shows, with the view left as it is")]
    public Option<string> Named { get; init; }

    [Description("Made when a page is drawn and released after it. A PDF and a printer take them. Windows prints the page beneath them as a picture at printer resolution")]
    public IO<Seq<PageMark>> Marks { get; init; } = IO.pure(Seq<PageMark>());

    public Option<FieldText> Header { get; init; }
    public Option<FieldText> Footer { get; init; }

    [Description("Rhino's settings of the page beyond its paper and scale. Any member of ViewCaptureSettings is one (`Step.Set`, or `Step.Write` for its methods)")]
    public Seq<Step<ViewCaptureSettings>> Steps { get; init; }

    [Description("Captures the part of the view a window covers in a picture of it at another size")]
    public static Step<ViewCaptureSettings> Window(Rectangle window, Size preview)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => {
            RhinoViewport? viewport = settings.GetViewport();
            using ViewportInfo? projection = viewport is null ? null : new ViewportInfo(viewport);
            Rectangle port = projection?.GetScreenPort() ?? Rectangle.Empty;
            return Fault.Unless(Viewports.Fits(window, preview) && port is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (window, preview, port)).Map(_ => {
                settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Window;
                settings.SetWindowRect(At(window.Left, window.Top), At(window.Right, window.Bottom));
                return unit;
            });

            Point2d At(int x, int y) => new(port.X + (double)x * port.Width / preview.Width, port.Y + (double)y * port.Height / preview.Height);
        }));

    [Description("Pixels of a part of each page, in dots from its top left, without drawing the rest of it")]
    public unsafe IO<Seq<T>> Read<T>(RhinoDoc doc, Rectangle part, Func<PixelView, T> read, Option<Guid> mode = default)
        => Pages(doc).Bind(pages => pages.MapM(page => page.Plain(settings => IO.lift(() => PixelView.Read(part, read, rows => Native.Sent(mode, shown =>
            DisplayNative.rhino_print_tile_read((CRhinoPrintInfo*)Interop.NativeNonConstPointer(settings), shown, part, *rows)), settings)).OnMainThread).Bracket())).Bracket();

    // --- [PAGES]

    internal IO<Seq<PrintedPage>> Pages(RhinoDoc doc)
        => _views.Match(
            Some: views => Viewports.Resolve(doc, views).Bind(rows => rows.Filter(row => Kind.ForAll(kind => row.Viewport.ViewportType == kind)).MapM(row => Page(doc, row))),
            None: () => IO.pure(_print.Map(print => new PrintedPage(this, print, text => FieldText.Format(doc, text))).ToSeq())).OnMainThread;

    private Fin<PagePrint> Fitted(Size pixels, Option<(UnitsNet.Length Width, UnitsNet.Length Height)> extent)
        => Fault.Unless(_density is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, _density).Bind(_ =>
            PagePrint.Validated(extent.Map(static size => new PrintPaper(size.Width, size.Height)).IfNone(() => new PrintPaper(
                UnitsNet.Length.FromInches(pixels.Width / _density), UnitsNet.Length.FromInches(pixels.Height / _density))), _density));

    private IO<PrintedPage> Page(RhinoDoc doc, ViewportRef row)
        => from layout in IO.lift(() => Optional(row.View as RhinoPageView).Filter(_ => Named.IsNone && row.Viewport.ViewportType is ViewportType.PageViewMainViewport))
           from extent in layout.Traverse(static page => Layouts.Extent(page)).As()
           from print in _print.Match(
               Some: stated => layout.Match(Some: stated.On, None: () => IO.pure(stated with { Page = None })),
               None: () => IO.lift(() => Fitted(row.Viewport.Size, extent)))
           from owner in IO.lift(() => row.View is RhinoPageView page
               ? toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                   SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, HiddenObjects = true, LockedObjects = true,
               })).Head
               : None)
           select new PrintedPage(this, print, text => FieldText.Format(doc, text, obj: owner, topParent: owner)) {
               Layout = layout,
               Settings = Some(Named.Match(
                   Some: name => (from free in use(() => new ViewportRef(row.View, new RhinoViewport(row.Viewport)))
                                  from shown in NamedViewState.Shown(doc, name, free.Viewport)
                                  from settings in Settings(free, print, layout)
                                  select settings).Bracket(),
                   None: () => Settings(row, print, layout)).OnMainThread),
           };

    private IO<ViewCaptureSettings> Settings(ViewportRef row, PagePrint print, Option<RhinoPageView> layout)
        => Scopes.Transfer(() => layout.Filter(_ => _print.IsNone).Match(
                Some: page => new ViewCaptureSettings(page, print.Density),
                None: () => new ViewCaptureSettings(row.View, print.Media, print.Density)),
            settings =>
                from free in IO.lift(() => row.Viewport.ParentView is null)
                from bound in when(free || row.Viewport.ViewportType is ViewportType.DetailViewport, IO.lift(() => settings.SetViewport(row.Viewport))).As()
                from owned in when(free, IO.lift(() => { settings.Document = row.View.Document; })).As()
                from applied in EditStage.InPlace<ViewCaptureSettings>().Apply(settings, _print.Map(_ => print.Applied).ToSeq() + Steps)
                from valid in IO.lift(Fault.Unless(applied.IsValid && applied.MediaSize is { Width: > 0, Height: > 0 },
                    RhinoReason.Invalid, (applied.MediaSize, applied.Resolution)))
                select applied);
}

internal sealed record PrintedPage(PageCapture Capture, PagePrint Print, Func<string, IO<string>> Format) {
    [Description("None for a blank sheet")]
    internal Option<IO<ViewCaptureSettings>> Settings { get; init; }

    internal Option<RhinoPageView> Layout { get; init; }

    internal PagePrint Ink => Settings.IsSome && Layout.IsNone ? Print with { Scale = None } : Print;

    internal IO<T> Drawn<T>(IO<ViewCaptureSettings> stated, Func<ViewCaptureSettings, IO<T>> draw)
        => IO.env.Bind(scope =>
            from settings in use(stated)
            from header in Capture.Header.Traverse(words => Format(words)).As()
            from footer in Capture.Footer.Traverse(words => Format(words)).As()
            from titled in IO.lift(() => {
                _ = header.Iter(words => settings.HeaderText = words);
                _ = footer.Iter(words => settings.FooterText = words);
            })
            from drawn in Layout.Match(
                Some: page => Print.Held(page, settings.DefaultPrintWidthMillimeters, draw(settings).Scoped(Some(scope))),
                None: () => draw(settings))
            select drawn);

    internal IO<(PrintedPage Page, Seq<PageMark> Marks, bool Rasterized)> Prepared
        => Capture.Marks.Map(marks => (this, marks, OperatingSystem.IsWindows() && Settings.IsSome && !marks.IsEmpty));

    internal IO<T> Plain<T>(Func<ViewCaptureSettings, IO<T>> draw)
        => from stated in IO.lift(Settings.ToFin(Fault.Of(RhinoReason.Unsupported, nameof(PageMark))))
           from unmarked in Capture.Marks.Bind(static marks => IO.lift(Fault.Unless(marks.IsEmpty, RhinoReason.Unsupported, nameof(PageMark)))).Bracket()
           from drawn in Drawn(stated, draw)
           select drawn;

    internal IO<(Bitmap Bitmap, Option<double> Density)> Picture
        => Plain(static settings => use(Calls.Of(() => ViewCapture.CaptureToBitmap(settings)).OnMainThread).Map(bitmap => (Bitmap: bitmap, Density: Some(settings.Resolution))));

    internal IO<XmlDocument> Drawing
        => Plain(static settings =>
            from drawn in Calls.Of(() => ViewCapture.CaptureToSvg(settings)).OnMainThread
            from root in IO.lift(() => Conversions.Required(drawn.DocumentElement))
            from sized in IO.lift(() => Seq((Side: "width", Dots: settings.MediaSize.Width), (Side: "height", Dots: settings.MediaSize.Height)).Iter(side =>
                root.SetAttribute(side.Side, string.Create(CultureInfo.InvariantCulture, $"{PagePrint.PointsPerInch * side.Dots / settings.Resolution}pt"))))
            from ordered in IO.lift(() => toSeq(drawn.GetElementsByTagName("text").OfType<XmlElement>())
                .Filter(static words => words.InnerText.AsSpan().ContainsAnyInRange('\u0590', '\u08FF') || words.InnerText.AsSpan().ContainsAnyInRange('\uFB1D', '\uFEFC')).Strict()
                .Iter(static words => words.InnerText = $"\u202D{words.InnerText}\u202C"))
            select drawn);

    // --- [PDF]

    internal static IO<Unit> Written(Seq<PrintedPage> pages, bool layers, Stream stream)
        => (from file in Calls.Of(static () => FilePdf.Create())
            from added in pages.IterM(page => page.Added(file, layers).Bracket())
            from written in IO.lift(() => file.Write(stream))
            select written).OnMainThread;

    private IO<Unit> Added(FilePdf pdf, bool layers) {
        int dots = int.CreateChecked(double.Ceiling(Print.Density));
        return Settings.Match(
            Some: stated => Drawn(stated, settings => Marked(pdf, layers && !settings.RasterMode, () => pdf.AddPage(settings), settings.Resolution)),
            None: () => IO.lift(PagePrint.Pixels(Print.Paper.Width.Inches.ToDouble(), Print.Paper.Height.Inches.ToDouble(), dots, MidpointRounding.ToEven))
                .Bind(size => Marked(pdf, layers, () => pdf.AddPage(size.Width, size.Height, dots), dots)));
    }

    private IO<Unit> Marked(FilePdf pdf, bool layers, Func<int> add, double dots)
        => from marks in Capture.Marks
           from number in IO.lift(() => {
               pdf.LayersAsOptionalContentGroups = layers;
               return add();
           })
           from present in IO.lift(Fault.Unless(number >= 0, RhinoReason.Declined, nameof(FilePdf.AddPage)))
           from drawn in marks.IterM(mark => Draw(pdf, number, dots, mark))
           select drawn;

    private IO<Unit> Draw(FilePdf pdf, int number, double dots, PageMark mark) {
        PagePrint ink = Ink;
        return mark switch {
            PageMark.Text text =>
                from words in Format(text.Content)
                let at = ink.At(text.Anchor, dots)
                let edge = text.Outline.IfNone((Color.Empty, UnitsNet.Length.Zero))
                from drawn in IO.lift(() => pdf.DrawText(number, words, at.X, at.Y, ink.Up(text.Height, PagePrint.PointsPerInch), text.Font, text.Fill, edge.Color,
                    ink.Up(edge.Width, PagePrint.PointsPerInch), (float)double.RadiansToDegrees(text.Rotation), text.Horizontal, text.Vertical))
                select drawn,
            PageMark.Line { Rest.IsEmpty: true } line => IO.lift(() => pdf.DrawLine(
                number, ink.At(line.Start, dots), ink.At(line.Next, dots), line.Stroke, ink.Up(line.Width, dots))),
            PageMark.Line line => IO.lift(() => pdf.DrawPolyline(
                number, line.Points(ink, dots), Conversions.Unset(line.Fill), line.Stroke, ink.Up(line.Width, dots))),
            PageMark.Image image => IO.lift(() => {
                RectangleF bounds = image.Bounds(ink, dots);
                pdf.DrawBitmap(number, image.Bitmap, bounds.X, bounds.Y, bounds.Width, bounds.Height, (float)double.RadiansToDegrees(image.Rotation));
            }),
        };
    }
}
