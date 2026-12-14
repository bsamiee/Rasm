using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport.Printing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CaptureRequest(double Density, Seq<Step<ViewCaptureSettings>> Steps) {
    public Option<Size> Media { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ViewCaptures {

    // --- [SETTINGS]

    public static IO<ViewCaptureSettings> Settings(ViewportRef row, CaptureRequest request)
        => Products.Transfer(() => row.View is RhinoPageView page && row.Viewport.ViewportType is ViewportType.PageViewMainViewport
                ? new ViewCaptureSettings(page, request.Density)
                : new ViewCaptureSettings(row.View, request.Media.IfNone(() => row.Viewport.Size), request.Density),
            settings =>
                from free in IO.lift(() => row.Viewport.ParentView is null)
                from bound in when(free || row.Viewport.ViewportType is ViewportType.DetailViewport, IO.lift(() => settings.SetViewport(row.Viewport))).As()
                from owned in when(free, IO.lift(() => { settings.Document = row.View.Document; })).As()
                from applied in Edits.Apply(Stage.InPlace<ViewCaptureSettings>(), settings, request.Steps)
                select applied);

    // --- [STEPS]

    public static Step<ViewCaptureSettings> Window(Point2d first, Point2d second) => Window(settings => settings.SetWindowRect(first, second));

    public static Step<ViewCaptureSettings> Window(Point3d first, Point3d second) => Window(settings => settings.SetWindowRect(first, second));

    private static Step<ViewCaptureSettings> Window(Action<ViewCaptureSettings> bound, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Set(settings => {
            settings.ViewArea = ViewCaptureSettings.ViewAreaMapping.Window;
            bound(settings);
        }, member, line);

    public static Step<ViewCaptureSettings> Margins(PrinterMargins inset)
        => Step.Of<ViewCaptureSettings>(settings => settings.SetMargins(UnitSystem.Millimeters, Millimeters(inset.Left), Millimeters(inset.Top), Millimeters(inset.Right), Millimeters(inset.Bottom)));

    public static Step<ViewCaptureSettings> Offset(ViewCaptureSettings.AnchorLocation anchor, bool fromMargin, UnitsNet.Length x, UnitsNet.Length y)
        => Set(settings => {
            settings.OffsetAnchor = anchor;
            settings.SetOffset(UnitSystem.Millimeters, fromMargin, Millimeters(x), Millimeters(y));
        });

    public static Step<ViewCaptureSettings> Scaled(DrawingScale scale)
        => Set(settings => settings.SetModelScaleToValue(Millimeters(scale.ToModel(UnitsNet.Length.FromMillimeters(1)))));

    private static Step<ViewCaptureSettings> Set(Action<ViewCaptureSettings> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Step.Derived<ViewCaptureSettings>(settings => IO.lift(() => write(settings)).Map(_ => settings), member, line);

    private static double Millimeters(UnitsNet.Length length) => length.Millimeters.ToDouble();

    // --- [SCOPES]

    public static IO<T> Clean<T>(RhinoDoc doc, ViewportSet views, IO<T> body)
        => Viewports.Resolve(doc, views).Bind(rows =>
                (from bare in rows.MapM(row => Off(doc, row.Viewport))
                 from inactive in toSeq(rows.Choose(static row => Optional(row.View as RhinoPageView)).DistinctBy(static page => page.RuntimeSerialNumber)).MapM(page =>
                     SharedSetting<Option<Guid>>.Hold(doc, page.RuntimeSerialNumber, () => Conversions.Present(page.ActiveDetailId), detail => Viewports.Activate(page, detail), None))
                 from selected in DocumentSelection.Read(doc)
                 from unselected in SharedSetting<DocumentSelection>.Hold(doc, nameof(DocumentSelection), () => selected, held => held.Restore(doc), new DocumentSelection())
                 from value in body
                 select value).Bracket())
            .Bracket();

    private static IO<Unit> Off(RhinoDoc doc, RhinoViewport viewport)
        => from grid in Off(doc, (viewport.Id, nameof(viewport.ConstructionGridVisible)), () => viewport.ConstructionGridVisible, visible => viewport.ConstructionGridVisible = visible)
           from axes in Off(doc, (viewport.Id, nameof(viewport.ConstructionAxesVisible)), () => viewport.ConstructionAxesVisible, visible => viewport.ConstructionAxesVisible = visible)
           from world in Off(doc, (viewport.Id, nameof(viewport.WorldAxesVisible)), () => viewport.WorldAxesVisible, visible => viewport.WorldAxesVisible = visible)
           select unit;

    private static IO<Unit> Off(RhinoDoc doc, object key, Func<bool> read, Action<bool> write)
        => SharedSetting<bool>.Hold(doc, key, read, value => IO.lift(() => write(value)), value: false);
}
