using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Skia.Benchmarks.Sessions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Benchmarks.Layout;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum VirtualListStep {
    Open = 0,
    PageDown = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Layout))]
public class LayoutsBenchmarks : MountedPanel {
    private const float RowExtent = 28f;
    private const float ScrollOffset = 960f;

    private static readonly Key s_listKey = new Key.Named("list");

    private Cascade? _root;
    private View? _view;
    private LayoutPass? _pass;

    [Params(400, 2_000, 10_000)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public VirtualListStep Step { get; init; }

    private protected override Action Begin(Mount mount) {
        SolvedTheme theme = mount.Theme;
        _root = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
        ImmutableArray<View> rows = RenderQueue(Rows);
        _view = new View.Scroll(PhysicalAxis.Vertical, new View.List(PhysicalAxis.Vertical, Ordinals(Rows), key => rows[(int)((Key.Ordinal)key).Index]) {
            Key = s_listKey,
            Extent = new StyleLength(RowExtent),
        });
        Seq<Key> listPath = [Pane, s_listKey];
        LayoutPass open = new([], [], theme.Host.Fonts, theme.Host.Format, Tier.Panel, Viewport.Width) {
            Shown = [(listPath, SKRect.Create(Viewport))],
        };
        LayoutPass pass = Step switch {
            VirtualListStep.Open => open,
            VirtualListStep.PageDown => open with {
                Prior = toHashMap(Layouts.Arrange(open, _root, Pane, _view, Viewport).Preorder.Map(static node => (node.Path, node))),
                Shown = [(listPath, SKRect.Create(0f, ScrollOffset, Viewport.Width, Viewport.Height))],
            },
        };
        _pass = pass;
        LayoutNode list = ListNode(Arranged());
        bool windowed = list.Frame.Height >= Rows * RowExtent && list.Children.Count is > 0 and < 120;
        bool positioned = Step switch {
            VirtualListStep.Open => list.Children.Head.Exists(static child => child.Path.Last == Some<Key>(new Key.Ordinal(0u))),
            VirtualListStep.PageDown => !list.Children.Exists(static child => child.Path.Last == Some<Key>(new Key.Ordinal(0u)))
                && list.Children.Exists(static child => child.Frame.Top >= ScrollOffset && child.Frame.Bottom <= ScrollOffset + Viewport.Height)
                && list.Children.Exists(child => pass.Prior.Find(child.Path).Exists(prior => ReferenceEquals(prior, child))),
        };
        DigestValidator.Require(nameof(Arrange), windowed && positioned);
        ulong expected = FrameDigest(list);
        return () => DigestValidator.RequireEqual(nameof(Arrange), expected, FrameDigest(ListNode(Arranged())));
    }

    [Benchmark]
    public object Arrange() => Arranged();

    private LayoutNode Arranged() => Layouts.Arrange(DigestValidator.Required(_pass), DigestValidator.Required(_root), Pane, DigestValidator.Required(_view), Viewport);

    private static LayoutNode ListNode(LayoutNode arranged)
        => arranged.Children.Find(static child => child.View is View.List).IfNone(static () => throw new InvalidDataException("The scroll container has no virtualized list."));

    private static ulong FrameDigest(LayoutNode list) => DigestValidator.HashSpan([list.Frame, .. list.Children.Map(static child => child.Frame)]);
}
