using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record AccessibilityPeers<TPeer>(AccessibilityTree Tree, HashMap<Key, TPeer> Peers) where TPeer : class {
    internal static AccessibilityPeers<TPeer> Empty { get; } = new(AccessibilityTree.Empty, []);

    internal Option<TPeer> Find(Key key) => Tree.Find(key).Bind(node => Peers.Find(node.FullPath));

    internal AccessibilityPeers<TPeer> Reconcile(AccessibilityTree tree, Func<AccessibilityNode, bool> native, Func<AccessibilityNode, TPeer> create)
        => new(tree, toHashMap(tree.Flattened.Filter(node => !native(node)).DistinctBy(static node => node.FullPath)
            .Select(node => (node.FullPath, Tree.FindByPath(node.FullPath).Filter(prior => prior.Role == node.Role)
                .Bind(prior => Peers.Find(prior.FullPath)).IfNone(() => create(node))))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AccessibilityNodes {
    internal static bool Includes(this AccessChangeKind change, AccessChangeKind choices) => (change & choices) is not AccessChangeKind.None;

    internal static Seq<(int Start, int End)> VisibleText(this TextSession session, SKRect viewport)
        => session.Geometry.Map(geometry => {
            string text = session.Selection.Text;
            Seq<(int Start, int End, int Following)> lines = [.. LanguageExt.List.unfold(Some(0), next => next.Map(offset => {
                (int start, int end) = geometry.LineRange(offset);
                int following = end < text.Length && text[end] is '\n' ? end + 1 : int.Max(offset + 1, end);
                return ((Start: start, End: end, Following: following),
                    end < text.Length && following <= text.Length ? Some(following) : Option<int>.None);
            }))];
            return toSeq(lines.DistinctBy(static range => (range.Start, range.End)))
                .Filter(range => geometry.FirstVisualLine(range.Start, range.End).IntersectsWith(viewport))
                .Fold(Seq<(int Start, int End, int Following)>(), static (ranges, next) => ranges.Head
                    .Filter(prior => prior.Following == next.Start)
                    .Match(Some: prior => Seq((prior.Start, next.End, next.Following)) + ranges.Tail, None: () => Seq(next) + ranges))
                .Rev().Map(static range => (range.Start, range.End));
        }).IfNone([]);

    extension(AccessibilityNode node) {
        internal Option<T> NativeIn<T>(HashMap<Key, T> controls)
            => node.NativeControl.Bind(controls.Find) || controls.Find(node.Key).Filter(_ => node.IsNative);

        internal Option<TextSession> SessionFor(Option<TextSession> session)
            => session.Filter(held => held.Field == node.FullPath);

        internal Option<string> TextStatus(Option<string> introduction = default) {
            Seq<string> parts = toSeq(Seq(introduction, node.Spoken.Validation.Filter(static validation => validation.Invalid)
                    .Bind(static validation => validation.Message), node.Spoken.StatusText)
                .Somes().Filter(static part => !string.IsNullOrWhiteSpace(part)).AsEnumerable().Distinct(StringComparer.Ordinal)).Strict();
            return parts.IsEmpty ? None : Some(string.Join(' ', parts));
        }

        internal bool IsSelected => node.Phase.Has(StyleState.Chosen) || node.Spoken.Collection.Exists(static collection => collection.Selected);

        internal bool IsCollection
            => node.Role == AccessRole.List || node.Role == AccessRole.TabList || node.Role == AccessRole.RadioGroup
                || node.Role == AccessRole.Tree || node.Role == AccessRole.Grid || node.Role == AccessRole.Menu;

        internal Seq<AccessibilityNode> Rows => node.Children.Filter(static child => child.Role == AccessRole.Row);

        internal Seq<AccessibilityNode> Cells => node.Children.Bind(static child => child.Role == AccessRole.Row ? child.Children : Seq(child));

        internal Option<AccessibilityNode> Cell(int row, int column)
            => node.Cells.Find(cell => cell.Spoken.Grid.Exists(grid => grid.RowIndex == Some(row) && grid.ColumnIndex == Some(column)))
                || node.Rows.At(row).Bind(held => held.Children.At(column));

        internal Seq<AccessibilityNode> Headers(Func<AccessGrid, Option<int>> position)
            => node.Cells.Filter(cell => cell.Spoken.Grid.Exists(grid => grid.IsHeader && position(grid) == Some(0)));
    }
}
