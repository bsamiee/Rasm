using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum CaptureContent {
    None = 0, Background = 1 << 0, Grid = 1 << 1, Axis = 1 << 2, LockedObjects = 1 << 3, Margins = 1 << 4, SelectedObjectsOnly = 1 << 5, ClippingPlanes = 1 << 6,
    Lights = 1 << 7, BackgroundBitmap = 1 << 8, Wallpaper = 1 << 9,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record CaptureArea {
    public sealed record View : CaptureArea;

    public sealed record Extents : CaptureArea;

    public sealed record Screen(Point2d First, Point2d Second) : CaptureArea;

    public sealed record World(Point3d First, Point3d Second) : CaptureArea;
}

public sealed record CaptureRequest(double Density, params Seq<Step<ViewCaptureSettings>> Steps) {
    private static readonly Seq<(CaptureContent Flag, Action<ViewCaptureSettings, bool> Draw)> s_drawn = [
        (CaptureContent.Background, static (settings, on) => settings.DrawBackground = on),
        (CaptureContent.Grid, static (settings, on) => settings.DrawGrid = on),
        (CaptureContent.Axis, static (settings, on) => settings.DrawAxis = on),
        (CaptureContent.LockedObjects, static (settings, on) => settings.DrawLockedObjects = on),
        (CaptureContent.Margins, static (settings, on) => settings.DrawMargins = on),
        (CaptureContent.SelectedObjectsOnly, static (settings, on) => settings.DrawSelectedObjectsOnly = on),
        (CaptureContent.ClippingPlanes, static (settings, on) => settings.DrawClippingPlanes = on),
        (CaptureContent.Lights, static (settings, on) => settings.DrawLights = on),
        (CaptureContent.BackgroundBitmap, static (settings, on) => settings.DrawBackgroundBitmap = on),
        (CaptureContent.Wallpaper, static (settings, on) => settings.DrawWallpaper = on),
    ];

    public Option<Size> Media { get; init; }

    // --- [STEPS]

    public static Step<ViewCaptureSettings> Area(CaptureArea area)
        => area switch {
            CaptureArea.View => Mapped(ViewCaptureSettings.ViewAreaMapping.View, None),
            CaptureArea.Extents => Mapped(ViewCaptureSettings.ViewAreaMapping.Extents, None),
            CaptureArea.Screen { First: var first, Second: var second } => Mapped(ViewCaptureSettings.ViewAreaMapping.Window, Some<Action<ViewCaptureSettings>>(settings => settings.SetWindowRect(first, second))),
            CaptureArea.World { First: var first, Second: var second } => Mapped(ViewCaptureSettings.ViewAreaMapping.Window, Some<Action<ViewCaptureSettings>>(settings => settings.SetWindowRect(first, second))),
        };

    public static Step<ViewCaptureSettings> Margins(PrinterMargins inset)
        => Step.Of<ViewCaptureSettings>(settings => settings.SetMargins(UnitSystem.Millimeters, Millimeters(inset.Left), Millimeters(inset.Top), Millimeters(inset.Right), Millimeters(inset.Bottom)));

    public static Step<ViewCaptureSettings> Offset(ViewCaptureSettings.AnchorLocation anchor, bool fromMargin, UnitsNet.Length x, UnitsNet.Length y)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => ignore(settings.OffsetAnchor = anchor))
            .Bind(_ => IO.lift(() => settings.SetOffset(UnitSystem.Millimeters, fromMargin, Millimeters(x), Millimeters(y)))));

    public static Step<ViewCaptureSettings> Scaled(Option<DrawingScale> scale)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => scale.Match(
            Some: held => settings.SetModelScaleToValue(Millimeters(held.ToModel(UnitsNet.Length.FromMillimeters(1)))),
            None: () => settings.SetModelScaleToFit(promptOnChange: false))));

    public static Step<ViewCaptureSettings> Shown(CaptureContent content)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => s_drawn.Iter(row => row.Draw(settings, content.HasFlag(row.Flag)))));

    private static Step<ViewCaptureSettings> Mapped(ViewCaptureSettings.ViewAreaMapping mapping, Option<Action<ViewCaptureSettings>> window)
        => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => ignore(settings.ViewArea = mapping)).Bind(_ => IO.lift(() => window.Iter(bound => bound(settings)))));

    private static double Millimeters(UnitsNet.Length length) => length.Millimeters.ToDouble();

    // --- [SETTINGS]

    internal IO<ViewCaptureSettings> Settings(ViewportRef row)
        => Products.Transfer(() => row.View is RhinoPageView page && row.Viewport.ViewportType is ViewportType.PageViewMainViewport
                ? new ViewCaptureSettings(page, Density)
                : new ViewCaptureSettings(row.View, Media.IfNone(() => row.Viewport.Size), Density),
            settings =>
                from free in IO.lift(() => row.Viewport.ParentView is null)
                from bound in when(free || row.Viewport.ViewportType is ViewportType.DetailViewport, IO.lift(() => settings.SetViewport(row.Viewport))).As()
                from owned in when(free, IO.lift(() => ignore(settings.Document = row.View.Document))).As()
                from applied in EditStage.InPlace<ViewCaptureSettings>().Apply(settings, Steps)
                select applied);
}

public closed record PageSource {
    public sealed record Views(ViewportSet Set, CaptureRequest Request, Option<ViewportType> Kind = default) : PageSource;

    public sealed record Named(string Name, ViewportTarget Viewport, CaptureRequest Request) : PageSource;

    internal IO<Seq<PrintedPage>> Pages(RhinoDoc doc)
        => this switch {
            Views { Set: var set, Request: var request, Kind: var kind } => Viewports.Resolve(doc, set)
                .Bind(rows => rows.Filter(row => kind.ForAll(held => row.Viewport.ViewportType == held)).MapM(row => Page(doc, row, request.Settings(row)))),
            Named { Name: var name, Viewport: var viewport, Request: var request } =>
                from row in Viewports.Resolve(doc, viewport)
                from index in NamedViews.Find(doc, name)
                from page in Page(doc, row, Projected(doc, row, index, request))
                select Seq(page),
        };

    private static IO<PrintedPage> Page(RhinoDoc doc, ViewportRef row, IO<ViewCaptureSettings> settings)
        => IO.lift(() => row.View is RhinoPageView page
                ? toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                    SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, HiddenObjects = true, LockedObjects = true,
                })).Head
                : None)
            .Map(owner => new PrintedPage(settings, runs => FieldFormulas.Format(doc, FieldFormulas.Text(runs), obj: owner, topParent: owner)));

    private static IO<ViewCaptureSettings> Projected(RhinoDoc doc, ViewportRef row, int index, CaptureRequest request)
        => from mode in use(Products.Of(() => row.Viewport.DisplayMode))
           from free in use(() => new ViewportRef(row.View, new RhinoViewport(), None))
           from sized in IO.lift(() => ignore(free.Viewport.Size = request.Media.IfNone(() => row.Viewport.Size)))
           from shown in IO.lift(() => ignore(free.Viewport.DisplayMode = mode))
           from restored in NamedViews.Applied(doc, index, free.Viewport, new RestorePacing.Immediate())
           from settings in request.Settings(free)
           select settings;
}

internal sealed record PrintedPage(IO<ViewCaptureSettings> Settings, Func<Seq<FieldRun>, IO<string>> Format) {
    internal IO<ViewCaptureSettings> Decorated(PageText text)
        => from settings in use(Settings)
           from header in Format(text.Header)
           from footer in Format(text.Footer)
           from written in IO.lift(() => ignore((settings.HeaderText, settings.FooterText) = (header, footer)))
           select settings;
}
