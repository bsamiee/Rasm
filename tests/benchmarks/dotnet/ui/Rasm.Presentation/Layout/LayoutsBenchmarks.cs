using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Presentation.Benchmarks.Mounting;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Benchmarks.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public enum VirtualListStep {
    Open = 0,
    PageDown = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Layout))]
public class LayoutsBenchmarks : IDisposable {
    private const float RowExtent = 28f;
    private const float ScrollOffset = 960f;
    private static readonly Key s_listKey = new Key.Named("list");

    private MountedPanel? _panel;
    private Cascade? _root;
    private View? _view;
    private LayoutPass? _pass;
    private HashMap<Seq<Key>, LayoutNode> _prior;
    private ulong _expected;

    [Params(400, 2_000, 10_000)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public VirtualListStep Step { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(TextScript.MixedBidi, MountedPanel.Viewport);
            _panel = panel;
            SolvedTheme theme = panel.SolvedTheme;
            _root = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
            ImmutableArray<View> rows = MountedPanel.RenderQueue(Rows, TextScript.MixedBidi);
            Seq<Key> keys = toSeq(Enumerable.Range(0, Rows)).Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();
            _view = new View.Scroll(PhysicalAxis.Vertical, new View.List(PhysicalAxis.Vertical, keys, key => rows[(int)((Key.Ordinal)key).Index]) {
                Key = s_listKey,
                Extent = new Metric.Points(RowExtent),
            });
            Seq<Key> listPath = [MountedPanel.Pane, s_listKey];
            SKSize viewport = MountedPanel.Viewport;
            LayoutPass openPass = new([], [], panel.Shaping, theme.Host.Format, Tier.Panel, viewport.Width) {
                Shown = [(listPath, SKRect.Create(viewport))],
            };
            (_prior, _pass) = Step switch {
                VirtualListStep.Open => (HashMap<Seq<Key>, LayoutNode>(), openPass),
                VirtualListStep.PageDown => PagePass(openPass, _root, _view, listPath, viewport),
            };
            LayoutNode list = ListNode(Arranged());
            bool windowed = list.Frame.Height >= Rows * RowExtent && list.Children.Count is > 0 and < 120;
            bool positioned = Step switch {
                VirtualListStep.Open => list.Children.Head.Exists(static child => child.Path.Last == Some<Key>(new Key.Ordinal(0u))),
                VirtualListStep.PageDown => !list.Children.Exists(static child => child.Path.Last == Some<Key>(new Key.Ordinal(0u)))
                    && list.Children.Exists(static child => child.Frame.Top >= ScrollOffset && child.Frame.Bottom <= ScrollOffset + MountedPanel.Viewport.Height)
                    && list.Children.Exists(child => _prior.Find(child.Path).Exists(prior => ReferenceEquals(prior, child))),
            };
            DigestValidator.Require(nameof(Arrange), windowed && positioned);
            _expected = FrameDigest(list);
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public object Arrange() => Arranged();

    private LayoutNode Arranged() => Layouts.Arrange(DigestValidator.Required(_pass), DigestValidator.Required(_root), MountedPanel.Pane, DigestValidator.Required(_view), MountedPanel.Viewport);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Arrange), _expected, FrameDigest(ListNode(Arranged())));
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }

    private static (HashMap<Seq<Key>, LayoutNode> Prior, LayoutPass Pass) PagePass(LayoutPass openPass, Cascade root, View view, Seq<Key> listPath, SKSize viewport) {
        LayoutNode opened = Layouts.Arrange(openPass, root, MountedPanel.Pane, view, viewport);
        HashMap<Seq<Key>, LayoutNode> prior = toHashMap(opened.Preorder.Map(static node => (node.Path, node)));
        return (prior, openPass with {
            Prior = prior,
            Shown = [(listPath, SKRect.Create(0f, ScrollOffset, viewport.Width, viewport.Height))],
        });
    }

    private static LayoutNode ListNode(LayoutNode arranged)
        => arranged.Children.Find(static child => child.View is View.List).IfNone(static () => throw new InvalidDataException("The scroll container has no virtualized list."));

    private static ulong FrameDigest(LayoutNode list) => DigestValidator.HashSpan([list.Frame, .. list.Children.Map(static child => child.Frame)]);
}
