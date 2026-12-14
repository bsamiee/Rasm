using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document.Tables;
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
        => (from selected in ObjectTarget.Selection(doc)
            from rows in Viewports.Resolve(doc, views)
            from scopes in IO.lift(() =>
                (rows.Bind(static row => Seq(
                        Scope(row.Viewport.ConstructionGridVisible, value => IO.lift(() => { row.Viewport.ConstructionGridVisible = value; })),
                        Scope(row.Viewport.ConstructionAxesVisible, value => IO.lift(() => { row.Viewport.ConstructionAxesVisible = value; })),
                        Scope(row.Viewport.WorldAxesVisible, value => IO.lift(() => { row.Viewport.WorldAxesVisible = value; }))))
                    + toSeq(rows.Choose(static row => Optional(row.View as RhinoPageView)).DistinctBy(static page => page.RuntimeSerialNumber))
                        .Map(static page => Scope(Conversions.Present(page.ActiveDetailId), detail => Viewports.Activate(page, detail)))
                    + Seq((Clear: IO.lift(() => ignore(doc.Objects.UnselectAll())), Restore: ObjectTarget.Reselected(doc, selected)))).Strict())
            from value in Products.Each(scopes.Map(static scope => scope.Clear)).Bind(_ => body)
                .Finally(Products.Each(scopes.Map(static scope => scope.Restore)).Map(unit))
            select value).Bracket();

    private static (IO<Unit> Clear, IO<Unit> Restore) Scope<T>(T held, Func<T, IO<Unit>> write) where T : struct => (write(default), write(held));
}
