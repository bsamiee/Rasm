using System.Globalization;
using BenchmarkDotNet.Attributes;
using NodaTime;
using Rasm.Benchmarking;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;

namespace Rasm.UI.Benchmarks.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AxisRegime {
    Linear = 0,
    Log = 1,
    SymLog = 2,
    Time = 3,
    Band = 4,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Plotting")]
public class AxisBenchmarks {
    private Axis? _axis;
    private ulong _expected;

    [ParamsAllValues]
    public AxisRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _axis = Regime switch {
            AxisRegime.Linear => new Axis.Linear(AxisRange.Validated(-37.5f, 1_250f).ThrowIfFail()),
            AxisRegime.Log => Axis.Log.Validated(AxisRange.Validated(0.01f, 1e6f).ThrowIfFail(), 10f).ThrowIfFail(),
            AxisRegime.SymLog => new Axis.SymLog(AxisRange.Validated(-1e4f, 1e4f).ThrowIfFail()),
            AxisRegime.Time => Axis.Time.Validated(AxisRange.Validated(0f, 45f * 86_400f).ThrowIfFail(), Instant.FromUtc(2026, 3, 20, 0, 0), DateTimeZoneProviders.Tzdb["Asia/Tehran"]).ThrowIfFail(),
            AxisRegime.Band => Axis.Band.Validated(toSeq(Range(0, 240)).Map(static index => string.Create(CultureInfo.InvariantCulture, $"bay-{index}")).Strict(), Fraction.Validated(0.2f).ThrowIfFail()).ThrowIfFail(),
        };
        _expected = Digest();
    }

    [Benchmark]
    public Seq<Tick> Ticks() => ProceduralFixtures.Required(_axis).Ticks(0.05f).Strict();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Ticks), _expected, Digest());

    private ulong Digest()
        => DigestValidator.RequireNonZeroDigest(nameof(Ticks), DigestValidator.HashSpan([.. Ticks().Map(static tick => tick.Major ? tick.Value : -tick.Value - 1f)]));
}
