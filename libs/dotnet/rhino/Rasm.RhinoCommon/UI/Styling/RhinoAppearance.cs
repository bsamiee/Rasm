using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoAppearance {
    public static HostEvent<Unit> Changed { get; } = (RhinoTheme.Changed + RhinoTheme.Current.Signal).PerTurn().Signal();

    // --- [SCALE]

    public static IO<float> Scale(Option<Control> owner = default, Option<RhinoDoc> doc = default)
        => IO.lift(() => Optional(Application.Instance).Bind(_ => {
            Option<Window> window = owner.Bind(static control => Optional(control.ParentWindow))
                || doc.Bind(static open => Optional(RhinoEtoApp.MainWindowForDocument(open)))
                || Optional(RhinoEtoApp.MainWindow);
            return window.Map(static held => held.LogicalPixelSize).Filter(ValidScale)
                || window.Bind(static held => Optional(held.Screen)).Map(static screen => screen.LogicalPixelSize).Filter(ValidScale)
                || Optional(Screen.PrimaryScreen).Map(static screen => screen.LogicalPixelSize).Filter(ValidScale);
        }).IfNone(1f)).OnMainThread;

    public static RectangleF Logical(System.Drawing.Rectangle device) {
        RectangleF screened = new(device.X, device.Y, device.Width, device.Height);
        return screened / Screen.FromRectangle(screened).LogicalPixelSize;
    }

    private static bool ValidScale(float scale) => float.IsFinite(scale) && scale > 0f;

    // --- [CHANGES]

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply, HostEvent<Unit>? changed = null)
        => Scopes.Owned(
            from post in MainLoop.Mailbox<Unit, Unit>(_ => Guarded(owner, apply))
            let queued = post(unit, unit)
            from themed in (changed ?? Changed).Within(_ => queued, Delivery.Posted)
            from watched in owner.Traverse(control => Watching(control, queued)).As()
            from initial in Guarded(owner, apply)
            select unit).Map(unit).OnMainThread;

    private static IO<Unit> Guarded(Option<Control> owner, IO<Unit> apply)
        => IO.lift(() => owner.ForAll(static control => !control.IsDisposed)).Bind(live => when(live, apply).As());

    private static IO<Unit> Watching(Control control, IO<Unit> notify)
        => from themed in HostEvent.Of<EventArgs>(handler => control.ThemeChanged += handler, handler => control.ThemeChanged -= handler).Within(_ => notify, Delivery.Posted)
           from loaded in HostedView.Loaded(control,
               IO.lift(() => Optional(control.ParentWindow)).Bind(window => window.Traverse(parent =>
                   HostEvent.Of<EventArgs>(handler => parent.LogicalPixelSizeChanged += handler, handler => parent.LogicalPixelSizeChanged -= handler)
                       .Within(_ => notify, Delivery.Posted)).As()).Map(unit) >> notify)
           select unit;
}
