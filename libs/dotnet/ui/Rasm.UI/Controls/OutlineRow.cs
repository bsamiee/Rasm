using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OutlineRow<T>(T Item, Key Key, int Depth, DisclosureState Disclosure) where T : notnull {
    internal Seq<View> Indented(Func<Key, Option<IO<Unit>>> toggle)
        => toSeq(Enumerable.Repeat(DisclosureState.Spacer, Depth)).Add(Disclosure.Drawn(toggle(Key), Key));

    internal static Seq<OutlineRow<T>> Flatten(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key,
        Func<T, Key, bool> open, Option<Func<T, bool>> kept = default)
        => roots.Bind(root => toSeq(SuperEnumerable.TraverseDepthFirst(Branch(root, 0, key, open),
                node => node.Opened ? children(node.Item).Map(item => Branch(item, node.Depth + 1, key, open)) : [])))
            .Strict().Rev()
            .Fold(Seq<OutlineRow<T>>(), (below, node) => Gather(below, node, children, kept));

    // --- [TRAVERSAL]

    private static (T Item, Key Key, int Depth, bool Opened) Branch(T item, int depth, Func<T, Key> key, Func<T, Key, bool> open) {
        Key at = key(item);
        return (item, at, depth, open(item, at));
    }

    private static Seq<OutlineRow<T>> Gather(Seq<OutlineRow<T>> below, (T Item, Key Key, int Depth, bool Opened) node,
        Func<T, Seq<T>> children, Option<Func<T, bool>> kept) {
        bool branches = node.Opened
            ? below.Head.Exists(next => next.Depth > node.Depth)
            : kept.Match(
                Some: matches => SuperEnumerable.TraverseDepthFirst(node.Item, item => children(item)).Skip(1).Any(matches),
                None: () => !children(node.Item).IsEmpty);
        return (branches, kept.ForAll(matches => matches(node.Item))) switch {
            (true, _) => new OutlineRow<T>(node.Item, node.Key, node.Depth, DisclosureState.Of(node.Opened)).Cons(below),
            (false, true) => new OutlineRow<T>(node.Item, node.Key, node.Depth, DisclosureState.Leaf).Cons(below),
            (false, false) => below,
        };
    }
}

[SmartEnum]
internal sealed partial class DisclosureState {
    public static readonly DisclosureState Leaf = new();
    public static readonly DisclosureState Closed = new();
    public static readonly DisclosureState Open = new();

    internal Option<bool> Expanded => Map<Option<bool>>(leaf: None, closed: false, open: true);

    internal static View Spacer { get; } = new View.Layers { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    internal static DisclosureState Of(bool open) => open ? Open : Closed;

    internal View Drawn(Option<IO<Unit>> toggle, Option<Key> owner = default)
        => Expanded.Map(shown => (View)new View.Layers {
            Key = owner.Map(static key => (Key)new Key.Named("Disclosure").Under(key)),
            Style = new(StyleRole.Chevron) { States = (shown ? [StyleState.Chosen] : HashSet<StyleState>.Empty).Union(toggle.IsSome ? [] : [StyleState.Disabled]) },
            Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Expanded = shown },
            Behavior = Behavior.None with { Part = toggle.Map(static run => (Part)new Part.Press(_ => run)) },
        }).IfNone(Spacer);
}
