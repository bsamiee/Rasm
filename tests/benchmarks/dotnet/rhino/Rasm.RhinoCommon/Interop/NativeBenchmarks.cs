using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Benchmarks.Interop;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Interop", "macOS")]
[SupportedOSPlatform("macos")]
public unsafe class NativeBenchmarks {
    private static readonly Func<StrongBox<int>, Fin<rasm_rhino_status>> s_counted = static received => {
        received.Value++;
        return rasm_rhino_status.done;
    };
    private readonly StrongBox<int> _received = new();
    private EnvIO? _scope;
    private GCHandle<object> _context;

    [Params(1, 1_000)]
    public int Events { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));
        _context = new GCHandle<object>(_received);
        _ = Delivered();
    }

    [Benchmark]
    public int Dispatch() {
        nint context = GCHandle<object>.ToIntPtr(_context);
        return Enumerable.Range(0, Events).Count(_ => Native.Dispatch((void*)context, s_counted) is rasm_rhino_status.done);
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Delivered();
        } finally {
            _context.Dispose();
            _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
        }
    }

    private Unit Delivered() {
        int before = _received.Value;
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"dispatch-{Events}"), Dispatch() == Events && _received.Value - before == Events);
        return unit;
    }
}
