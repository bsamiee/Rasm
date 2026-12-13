using Rasm.Rhino.Persistence;
using Rasm.Rhino.UI.Rows;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);

    public Seq<int> Locked { get; init; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetResidence {
    public sealed record Removed(Guid Object) : WidgetResidence;
    public sealed record Detached(Guid Object) : WidgetResidence;
}

public sealed record WidgetBinding<T>(IO<T> Read, Func<Edit<Func<T, Fin<T>>>, IO<Unit>> Edited) where T : notnull {
    public Option<HostEvent<Unit>> Changed { get; init; }
    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }
    public Option<Func<Transform, IO<Unit>>> Transforming { get; init; }
    public Option<Func<T, Seq<uint>, Fin<T>>> GripsDeleted { get; init; }
    public Option<Func<WidgetResidence, IO<Unit>>> ResidenceChanged { get; init; }
    public bool Follows { get; init; }
    public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);

    public static WidgetBinding<T> Of(Preference<T> held) => Of(held.Read, held.Write) with { Changed = Some(held.Signal) };

    internal static WidgetBinding<T> Of(IO<T> read, Func<T, IO<Unit>> write)
        => new(read, edit => edit.Applied.Traverse(change => read.Bind(current => IO.lift(change(current))).Bind(write)).As().Map(static _ => unit));
}
