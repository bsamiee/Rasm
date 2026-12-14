using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Rows;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);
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
    public IO<Option<Func<T, T, bool>>> Locks { get; init; } = IO.pure(Option<Func<T, T, bool>>.None);

    public WidgetBinding(Preference<T> held) : this(held.Write, held.Read) => Changed = Some(held.Signal);

    internal WidgetBinding(Func<T, IO<Unit>> write, IO<T> read)
        : this(read, edit => edit.Applied.Traverse(change => read.Bind(current => IO.lift(change(current))).Bind(write)).As().Map(static _ => unit)) { }
}
