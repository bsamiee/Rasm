using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectPicker<T>(Bound<Picked<T>> Value, Func<RhinoDoc, IO<Picked<T>>> Pick) : View.Component where T : notnull {
    public override View Drawn(Context context) => Picked<T>.Drawn(Value, Pushed);

    private IO<Picked<T>> Pushed(RhinoDoc doc)
        => IO.lift(() => toSeq(EtoExtensions.WindowsFromDocument<Eto.Forms.Window>(doc)).Find(static window => window.HasFocus)).Bind(focused => focused.Match(
            Some: window => Products.Captured<Picked<T>>(answer => IO.lift(() => window.PushPickButton((_, _) => answer(Session.Run(Pick(doc)))))),
            None: () => Pick(doc)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectPicker {
    public static Field<TState, Picked<T>> Of<TState, T>(Expression<Func<TState, Picked<T>>> member, Func<RhinoDoc, IO<Picked<T>>> pick) where TState : notnull where T : notnull
        => Row<TState>.Of(member) with { Control = new FieldForm<Picked<T>>.Drawn(bound => new ObjectPicker<T>(bound, pick)) };
}
