using Rasm.Rhino.Persistence;
using Rasm.Rhino.UI.Rows;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);

    public Seq<int> Locked { get; init; }
}

public sealed record WidgetBinding<T>(IO<T> Read, Func<Edit<T>, IO<Unit>> Edited) where T : notnull {
    public Option<HostEvent<Unit>> Changed { get; init; }
    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }
    public bool Follows { get; init; }
    public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);

    public static WidgetBinding<T> Of(Preference<T> held) =>
        new(held.Read, edit => edit.Applied.Traverse(held.Write).As().Map(static _ => unit)) { Changed = Some(held.Signal) };
}
