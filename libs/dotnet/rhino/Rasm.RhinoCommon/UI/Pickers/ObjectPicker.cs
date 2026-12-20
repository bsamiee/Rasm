using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Presentation;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rhino;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Picked<T>(T Value, string Name) where T : notnull {
    public override string ToString() => Name;
}

public sealed record ObjectPicker<T>(Bound<Picked<T>> Value, Func<RhinoDoc, IO<Picked<T>>> Pick) : View.Component where T : notnull {
    public override View Drawn(Context context)
        => Picker.Drawn(Value, static picked => picked.Name, doc =>
            IO.lift(() => Optional(EtoExtensions.WindowsFromDocument<Eto.Forms.Window>(doc).FirstOrDefault(static window => window.HasFocus)))
                .Bind(focused => focused.Match(
                    Some: window => Calls.Captured<Picked<T>>(answer => IO.lift(() => window.PushPickButton((_, _) => answer(Session.Run(Pick(doc)))))),
                    None: () => Pick(doc))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectPicker {
    public static Field<TState, Picked<T>> Of<TState, T>(Expression<Func<TState, Picked<T>>> member, Func<RhinoDoc, IO<Picked<T>>> pick) where TState : notnull where T : notnull
        => Row.Of(member) with { Control = new FieldForm<Picked<T>>.Drawn(bound => new ObjectPicker<T>(bound, pick)) };
}

internal static class Picker {
    internal static View Drawn<T>(Bound<T> value, Func<T, string> name, Func<RhinoDoc, IO<T>> pick) where T : notnull
        => new FileField<T>(value) {
            Named = Some(name),
            Pick = Some<Func<SKRect, IO<Option<T>>>>(_ => new DocumentSource.Modeless()
                .Use(doc => (StockDialog.Attended >> pick(doc)).OnMainThread)
                .Map(static chosen => Some(chosen))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<T>.None))),
        };
}
