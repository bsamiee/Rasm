using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class StyleSlot<T>(Func<T, DisplayModeAppearance>? appearance = null, Func<DisplayModeAppearance>? reset = null) where T : notnull {
    public StyleSlot(ModeSetting<T> attribute) : this(attribute.Set, attribute.Reset) { }
    public StyleSlot(ModeField<T> field) : this(field.Set, field.Reset) { }

    internal DisplayModeAppearance Lower(T value) => appearance?.Invoke(value) ?? DisplayModeAppearance.Empty;
    internal DisplayModeAppearance Basis() => reset?.Invoke() ?? DisplayModeAppearance.Empty;
}

public sealed partial record ViewportStyle {
    private sealed record Value(Option<object> Authored, Func<DisplayModeAppearance> Lower);

    private sealed record Evaluation(object Identity, Func<Func<object, Fin<Option<Value>>>, Fin<Option<Value>>, Fin<Option<Value>>> Run) {
        public bool Equals([NotNullWhen(true)] Evaluation? other) => other is not null && Equals(Identity, other.Identity);
        public override int GetHashCode() => Identity.GetHashCode();
    }

    private sealed record Assignment(bool Replaces, Seq<Evaluation> Edits) {
        internal Assignment Overlay(Assignment later)
            => later.Replaces ? later : this with { Edits = Edits + later.Edits };
    }

    private HashMap<object, Assignment> Assignments { get; init; }
    private Seq<object> Order { get; init; }

    public ViewportStyle With<T>(StyleSlot<T> slot, T value) where T : notnull
        => Assigned(slot, new(Replaces: true, [new Evaluation(value, (_, _) => Some(Resolved(slot, value)))]));

    public ViewportStyle Linked<T, TSource>(StyleSlot<T> slot, StyleSlot<TSource> source, Func<TSource, T> derive)
        where T : notnull
        where TSource : notnull
        => Assigned(slot, new(Replaces: true, [new Evaluation((source, derive), (read, _) => read(source)
            .Map(found => Authored<TSource>(found).Map(value => Resolved(slot, derive(value)))))]));

    public ViewportStyle Linked<T, TFirst, TSecond>(StyleSlot<T> slot, StyleSlot<TFirst> first, StyleSlot<TSecond> second, Func<TFirst, TSecond, T> derive)
        where T : notnull
        where TFirst : notnull
        where TSecond : notnull
        => Assigned(slot, new(Replaces: true, [new Evaluation((first, second, derive), (read, _) =>
            from left in read(first)
            from right in read(second)
            select from a in Authored<TFirst>(left)
                   from b in Authored<TSecond>(right)
                   select Resolved(slot, derive(a, b)))]));

    public ViewportStyle Edited<T>(StyleSlot<T> slot, Func<T, T> change) where T : notnull
        => Assigned(slot, new(Replaces: false, [new Evaluation(change, (_, previous) => previous.Map(found => Authored<T>(found)
            .Map(value => Resolved(slot, change(value))) || found))]));

    public ViewportStyle Without<T>(StyleSlot<T> slot) where T : notnull
        => this with { Assignments = Assignments.Remove(slot), Order = Order.Filter(key => key != slot).Strict() };

    public ViewportStyle Reset<T>(StyleSlot<T> slot) where T : notnull
        => Assigned(slot, new(Replaces: true, [new Evaluation(typeof(StyleSlot<T>), (_, _) => Some(new Value(None, slot.Basis)))]));

    public Option<T> Read<T>(StyleSlot<T> slot) where T : notnull
        => Authored<T>(Resolve(slot, []).ToOption().Flatten());

    public Fin<DisplayModeAppearance> Compile()
        => Order.Traverse(slot => Resolve(slot, [])).As().Map(values => values.Somes()
            .Fold(DisplayModeAppearance.Empty, static (appearance, value) => appearance + value.Lower()));

    public DisplayModeAppearance Appearance => Compile().IfFail(static error => new DisplayModeAppearance([Step.Write<DisplayModeDescription>(_ => IO.fail<Unit>(error))], []));

    public DisplayModeDefinition Mode(string name, Guid basis, Option<DisplayModeBasis> inheritance = default)
        => new(name, basis) { Basis = inheritance, Appearance = Appearance };

    public static ViewportStyle operator +(ViewportStyle earlier, ViewportStyle later) => new() {
        Assignments = earlier.Assignments.AddOrUpdateRange(later.Order.Map(slot => (slot,
            earlier.Assignments.Find(slot).Map(first => first.Overlay(later.Assignments[slot])).IfNone(() => later.Assignments[slot])))),
        Order = (earlier.Order.Filter(slot => !later.Assignments.ContainsKey(slot)) + later.Order).Strict(),
    };

    private ViewportStyle Assigned(object slot, Assignment assignment) => this with {
        Order = Order.Filter(key => key != slot).Add(slot).Strict(),
        Assignments = Assignments.AddOrUpdate(slot, Assignments.Find(slot).Map(previous => previous.Overlay(assignment)).IfNone(assignment)),
    };

    private Fin<Option<Value>> Resolve(object slot, HashSet<object> path)
        => path.Contains(slot)
            ? Fault.Of(RhinoReason.Circular, slot.GetType())
            : Assignments.Find(slot).Match(
                Some: assignment => {
                    Func<object, Fin<Option<Value>>> siblings = next => Resolve(next, path.Add(slot));
                    return assignment.Edits.Fold((Fin<Option<Value>>)Option<Value>.None, (previous, edit) => edit.Run(siblings, previous));
                },
                None: static () => Option<Value>.None);

    private static Option<T> Authored<T>(Option<Value> value) where T : notnull => value.Bind(static held => held.Authored).Map(static held => (T)held);

    private static Value Resolved<T>(StyleSlot<T> slot, T value) where T : notnull => new(Some<object>(value), () => slot.Lower(value));
}
