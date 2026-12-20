using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SuperLinq;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OutlineRow<T>(T Item, Key Key, int Depth, DisclosureState Disclosure) where T : notnull {
    internal Seq<View> Indented(Func<Key, Option<IO<Unit>>> toggle)
        => toSeq(Enumerable.Repeat(DisclosureState.Spacer, Depth)).Add(Disclosure.Drawn(toggle(Key), Key));

    internal static Seq<OutlineRow<T>> Flatten(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key,
        Func<T, Key, bool> open, Option<Func<T, bool>> kept = default) {
        return roots.Bind(root => toSeq(SuperEnumerable.TraverseDepthFirst(Branch(root, 0),
                node => node.Opened ? children(node.Item).Map(item => Branch(item, node.Depth + 1)) : [])))
            .Strict().Rev().Fold(Seq<OutlineRow<T>>(), Gather);

        (T Item, Key Key, int Depth, bool Opened) Branch(T item, int depth) {
            Key at = key(item);
            return (item, at, depth, open(item, at));
        }

        Seq<OutlineRow<T>> Gather(Seq<OutlineRow<T>> below, (T Item, Key Key, int Depth, bool Opened) node) {
            bool branches = node.Opened
                ? below.Head.Exists(next => next.Depth > node.Depth)
                : kept.Match(
                    Some: matches => SuperEnumerable.TraverseDepthFirst(node.Item, item => children(item)).Skip(1).Any(matches),
                    None: () => !children(node.Item).IsEmpty);
            return branches || kept.ForAll(matches => matches(node.Item))
                ? new OutlineRow<T>(node.Item, node.Key, node.Depth, branches ? DisclosureState.Of(node.Opened) : DisclosureState.Leaf).Cons(below)
                : below;
        }
    }
}

[SmartEnum]
internal sealed partial class DisclosureState {
    public static readonly DisclosureState Leaf = new(None);
    public static readonly DisclosureState Closed = new(expanded: false);
    public static readonly DisclosureState Open = new(expanded: true);

    internal Option<bool> Expanded { get; }

    internal static View Spacer { get; } = new View.Layers { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    internal static DisclosureState Of(bool open) => open ? Open : Closed;

    internal static HashSet<StyleState> Marks(bool expanded, bool enabled)
        => HashSet<StyleState>().Union(expanded ? [StyleState.Chosen] : []).Union(enabled ? [] : [StyleState.Disabled]);

    internal View Drawn(Option<IO<Unit>> toggle, Option<Key> owner = default)
        => Expanded.Map(shown => (View)new View.Layers {
            Key = owner.Map(static key => new Key.Named(nameof(Disclosure)).Under(key)),
            Style = new(StyleRole.Chevron) { States = Marks(shown, toggle.IsSome) },
            Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Expanded = shown },
            Behavior = Behavior.None with { Part = toggle.Map(static run => (Part)new Part.Press(_ => run)) },
        }).IfNone(Spacer);
}
