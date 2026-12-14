using Rasm.RhinoCommon.Persistence;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Edit<T> where T : notnull {
    public Option<T> Held => Switch(changed: static held => Some(held.Value), cancel: static _ => Option<T>.None);

    public Option<T> Applied => Switch(changed: static held => held.Applies ? Some(held.Value) : None, cancel: static _ => Option<T>.None);

    public Edit<TOut> Mapped<TOut>(Func<T, TOut> into) where TOut : notnull
        => Switch<Func<T, TOut>, Edit<TOut>>(into, changed: static (map, held) => new Edit<TOut>.Changed(held.Applies, map(held.Value)), cancel: static (_, _) => new Edit<TOut>.Cancel());

    public sealed record Changed(bool Applies, T Value) : Edit<T>;

    public sealed record Cancel : Edit<T>;
}

internal sealed record RowTarget<T>(IO<Option<T>> Read, Func<T, IO<IO<Unit>>> Preview, Func<IO<Unit>, T, IO<Unit>> Commit) where T : notnull {
    internal IO<Option<T>> Shown { get; init; } = Read;

    internal RowTarget<TPart> At<TPart>(Func<T, TPart> get, Func<T, TPart, Fin<T>> set) where TPart : notnull
        => new(
            Read.Map(held => held.Map(get)),
            part => Placed(set, part).Bind(Preview),
            (restore, part) => Placed(set, part).Bind(next => Commit(restore, next))) { Shown = Shown.Map(held => held.Map(get)) };

    private IO<T> Placed<TPart>(Func<T, TPart, Fin<T>> set, TPart part) => Read.Bind(held => IO.lift(Conversions.Required(held).Bind(whole => set(whole, part))));
}

public sealed record RowValue<T> where T : notnull {
    internal RowValue(Seq<RowTarget<T>> targets) => Targets = targets.Strict();

    public RowValue(IO<Option<T>> read, Func<Edit<T>, IO<Unit>> edited) : this([new RowTarget<T>(
        read,
        value => edited(new Edit<T>.Changed(Applies: false, value)).Map(_ => edited(new Edit<T>.Cancel())),
        (_, value) => edited(new Edit<T>.Changed(Applies: true, value)))]) { }

    public Seq<HostEvent<Unit>> Changes { get; init; }

    internal Seq<RowTarget<T>> Targets { get; }

    public IO<Option<T>> Shown
        => Products.Each(Targets.Map(static target => target.Shown))
            .Map(static values => values.Head.Filter(first => values.ForAll(value => value == first)).Flatten());

    public RowValue<TPart> At<TPart>(Func<T, TPart> get, Func<T, TPart, Fin<T>> set) where TPart : notnull
        => new(Targets.Map(target => target.At(get, set))) { Changes = Changes };

    public static implicit operator RowValue<T>(Preference<T> preference) => RowValue.Of(preference);

    public static implicit operator RowValue<T>(Preference<Option<T>> preference)
        => new([new RowTarget<T>(preference.Read, value => preference.Swap(value), (_, value) => preference.Write(value))]) { Changes = [preference.Signal] };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RowEditor<T> where T : notnull {
    private readonly IO<RowValue<T>> _latest;
    private readonly Ref<Option<IO<Unit>>> _restore;

    internal RowEditor(IO<RowValue<T>> latest, Ref<Option<IO<Unit>>> restore) => (_latest, _restore) = (latest, restore);

    public IO<Option<T>> Shown => _latest.Bind(static value => value.Shown);

    public RowEditor<TPart> At<TPart>(Func<T, TPart> get, Func<T, TPart, Fin<T>> set) where TPart : notnull
        => new(_latest.Map(value => value.At(get, set)), _restore);

    public IO<Unit> Edited(Edit<T> edit) => Changed(edit.Mapped(static value => fun((Option<T> _) => (Fin<Option<T>>)Some(value))));

    public IO<Unit> Changed(Edit<Func<Option<T>, Fin<Option<T>>>> edit)
        => edit.Switch(
            this,
            changed: static (editor, held) =>
                from value in editor._latest
                from staged in Products.Each(value.Targets.Map(target => target.Read.Bind(prior => IO.lift(held.Value(prior))).Map(next => next.Map(part => (Target: target, Next: part)))))
                from sent in held.Applies ? editor.Committed(staged.Somes()) : editor.Previewed(staged.Somes())
                select sent,
            cancel: static (editor, _) => editor.Restored.Bind(static restore => restore));

    public IO<IO<Unit>> Following(IO<Unit> shown)
        => from environment in IO.env
           from followed in IO.lift(static () => Ref(Option<Owned<RowValue<T>>>.None))
           select (from value in _latest
                   from held in followed.ValueIO
                   from attached in unless(held.Exists(owned => ReferenceEquals(owned.Value, value)), value.Changes.IsEmpty
                       ? Products.Clear(followed)
                       : Products.Replace(followed, Subscriptions.Merged(value.Changes).Attach(_ => shown.OnUiThread()).Map(_ => value)).Map(unit)).As()
                   select unit).Scoped(environment);

    private IO<IO<Unit>> Restored => _restore.Exchange(static _ => None).Map(static prior => prior.IfNone(unitIO));

    private IO<Unit> Previewed(Seq<(RowTarget<T> Target, T Next)> staged)
        => Preference.Swap(staged.Map(static row => row.Target.Preview(row.Next)))
            .Bind(restore => atomicIO(() => ignore(_restore.Value |= Some(restore))));

    private IO<Unit> Committed(Seq<(RowTarget<T> Target, T Next)> staged)
        => Restored.Bind(restore => Products.Each(staged.Map(row => row.Target.Commit(restore, row.Next))).Map(unit));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RowValue {
    public static IO<RowEditor<T>> Open<T>(IO<RowValue<T>> latest) where T : notnull
        => IO.lift(() => new RowEditor<T>(latest, Ref(Option<IO<Unit>>.None)));

    public static RowValue<T> Of<T>(params Seq<Preference<T>> targets) where T : notnull
        => new(targets.Map(static target => new RowTarget<T>(target.Read.Map(Some), target.Swap, (_, value) => target.Write(value)))) {
            Changes = targets.Map(static target => target.Signal).Strict(),
        };

    public static RowValue<T> Of<T>(Option<T> value, Func<Edit<T>, IO<Unit>> edited) where T : notnull => new(IO.pure(value), edited);
}
