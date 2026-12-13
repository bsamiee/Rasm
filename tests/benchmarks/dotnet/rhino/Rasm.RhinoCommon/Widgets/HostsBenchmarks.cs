using System.Globalization;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Widgets;
using Rhino;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class HostsBenchmarks {
    private RhinoDoc? _document;
    private WidgetHost.Overlay? _host;
    private EnvIO? _scope;
    private Widget? _grid;
    private ulong _expected;

    [Params(1_000, 100_000)]
    public int Primitives { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));
        _document = RhinoBenchHost.OpenDocument();
        _host = new WidgetHost.Overlay { Document = Some(_document) };
        _grid = WidgetFixtures.Gridlines(Primitives);
        _expected = DigestValidator.RequireNonZeroDigest(Label, Digest(Show()));
    }

    [Benchmark]
    public BoundingBox Show()
        => RhinoBenchHost.Run(Hosts.Show(WidgetFixtures.Static, _ => ProceduralFixtures.Required(_grid), ProceduralFixtures.Required(_host))
            .Bind(static shown => shown.Bounds)
            .Bracket());

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Label, _expected, Digest(Show()));
            _ = DisplayBenchHarness.RequireCleanAudit(ProceduralFixtures.Required(_document), nameof(HostsBenchmarks));
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private ulong Digest(BoundingBox bounds) {
        DigestValidator.Require(Label, bounds.IsValid && bounds.Contains(Point3d.Origin) && bounds.Contains(new Point3d(Primitives - 1, 1d, 0d)));
        return DigestValidator.HashSpan([bounds.Min, bounds.Max]);
    }

    private string Label => string.Create(CultureInfo.InvariantCulture, $"show-{Primitives}");
}
