using System.Collections.Generic;
using System.Globalization;
using CommunityToolkit.HighPerformance.Buffers;
using Rhino;
using SuperLinq;

using Rasm.Traversals;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Declaration<T>(string Caption, Measure Measure, bool Locked, Action<T, Span<double>> Read, Func<T, ReadOnlySpan<double>, Fin<T>> Set) {
    public Fin<T> Changed(T current, (int At, double Value)[] changes) {
        using MemoryOwner<double> row = Row();
        Read(current, row.Span);
        System.Array.ForEach(changes, change => row.Span[change.At] = change.Value);
        return Set(current, row.Span);
    }

    public Fin<T> Displaced(T current) {
        using MemoryOwner<double> row = Row();
        Read(current, row.Span);
        Measure.Components.AsEnumerable().ForEach((component, at) => row.Span[at] = row.Span[at].Equals(component.Range.High) ? component.Range.Low : component.Range.High);
        return Set(current, row.Span);
    }

    public MemoryOwner<double> Row() => MemoryOwner<double>.Allocate(Measure.Components.Count, AllocationMode.Clear);
}

public sealed class DeclaredProperty<T> {
    private readonly Declaration<T> _declared;

    internal DeclaredProperty(Declaration<T> declared, T state, ReadOnlySpan<double> values) => (_declared, State, Values) = (declared, state, [.. values]);

    public T State { get; }

    public Seq<double> Values { get; }

    public string Caption => _declared.Caption;

    public Measure Measure => _declared.Measure;

    public bool Locked => _declared.Locked;

    public string Captioned(int component) => Values.Count is 1 ? Caption : string.Create(CultureInfo.InvariantCulture, $"{Caption} {component + 1}");

    public Fin<T> Set(T current, ReadOnlySpan<double> values) => _declared.Set(current, values);

    public Func<T, Fin<T>> With(int component, double value) => current => _declared.Changed(current, [(component, value)]);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Declarations<T>(T state, StateReading reading, Option<Func<T, T, bool>> locks, Pool<double> values, Func<Measure, bool, uint> declared) {

    // --- [STATE]

    private readonly List<(Declaration<T> Declared, int First)> _properties = [];
    private readonly List<Func<T, EditArgument, IO<Func<T, Fin<T>>>>> _edits = [];

    public bool Observed => reading.Observed;

    public int Width => _properties is [.., var last] ? last.First + last.Declared.Measure.Components.Count : 0;

    public Seq<DeclaredProperty<T>> Properties
        => toSeq(_properties).Map(held => new DeclaredProperty<T>(held.Declared, state, values.Rows.Slice(held.First, held.Declared.Measure.Components.Count))).Strict();

    // --- [DECLARATIONS]

    public WidgetState<T> State => new(state, reading, Property, Edit);

    public Option<WidgetState<TItem>> Each<TItem>(Func<T, Seq<TItem>> items, Func<T, Seq<TItem>, T> set)
        => items(state).Head.Map(head => new WidgetState<TItem>(head, reading,
            property => Property(new Declaration<T>(property.Caption, property.Measure, property.Locked,
                (whole, written) => Merged(items(whole), property, written),
                (whole, given) => Spread(items(whole), property, given).Map(changed => set(whole, changed)))),
            run => Edit((whole, given) => items(whole).MapM(item => run(item, given)).Map<Func<T, Fin<T>>>(changes =>
                current => items(current).Zip(changes).Traverse(static pair => pair.Second(pair.First)).As().Map(changed => set(current, changed))))));

    private uint Property(Declaration<T> property) {
        Declaration<T> held = property.Locked || !locks.Exists(reaches => property.Displaced(state).Exists(next => reaches(state, next))) ? property : property with { Locked = true };
        uint first = declared(held.Measure, held.Locked);
        values.Add(held.Measure.Components.Count, held.Read, state);
        _properties.Add((held, (int)first));
        return first;
    }

    private StateEdit Edit(Func<T, EditArgument, IO<Func<T, Fin<T>>>> run) {
        _edits.Add(run);
        return new StateEdit { Index = (uint)_edits.Count - 1u };
    }

    // --- [STEPS]

    public Func<T, Fin<T>> Stepped(double[] moved, ReadOnlyMemory<double> shown, ReadOnlyMemory<double> original) {
        Func<int, bool> differs = at => !moved[at].Equals(shown.Span[at]) || !moved[at].Equals(original.Span[at]);
        (Declaration<T> Declared, (int At, double Value)[] Changes)[] changes = [.. _properties
            .Where(property => !moved.AsSpan(property.First, property.Declared.Measure.Components.Count).SequenceEqual(shown.Span.Slice(property.First, property.Declared.Measure.Components.Count))
                || !moved.AsSpan(property.First, property.Declared.Measure.Components.Count).SequenceEqual(original.Span.Slice(property.First, property.Declared.Measure.Components.Count)))
            .Select(property => (property.Declared, Enumerable.Range(property.First, property.Declared.Measure.Components.Count).Where(differs).Select(at => (at - property.First, moved[at])).ToArray()))];
        return current => changes.Aggregate(Fin.Succ(current), static (stepped, property) => stepped.Bind(next => property.Declared.Changed(next, property.Changes)));
    }

    public double[] Read(T current, double[] written) {
        _properties.ForEach(property => property.Declared.Read(current, written.AsSpan(property.First, property.Declared.Measure.Components.Count)));
        return written;
    }

    public IO<Func<T, Fin<T>>> Ran(T current, uint edit, EditArgument given)
        => IO.lift(Conversions.Within((int)edit, _edits.Count)).Bind(_ => _edits[(int)edit](current, given));

    // --- [SELECTIONS]

    private static void Merged<TItem>(Seq<TItem> items, Declaration<TItem> property, Span<double> written) {
        using MemoryOwner<double> shared = property.Row();
        using MemoryOwner<double> own = property.Row();
        items.Head.Iter(head => property.Read(head, shared.Span));
        items.Tail.AsEnumerable().ForEach(item => {
            property.Read(item, own.Span);
            Enumerable.Range(0, property.Measure.Components.Count).Where(at => !own.Span[at].Equals(shared.Span[at])).ForEach(at => shared.Span[at] = RhinoMath.UnsetValue);
        });
        shared.Span.CopyTo(written);
    }

    private static Fin<Seq<TItem>> Spread<TItem>(Seq<TItem> items, Declaration<TItem> property, ReadOnlySpan<double> given) {
        (int At, double Value)[] changes = [.. given.ToArray().Index().Where(static row => RhinoMath.IsValidDouble(row.Item))];
        return items.Traverse(item => property.Changed(item, changes)).As();
    }
}
