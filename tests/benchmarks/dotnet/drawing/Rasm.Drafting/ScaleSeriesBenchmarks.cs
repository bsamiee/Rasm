using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ScaleRegime {
    Architectural = 0,
    Engineering = 1,
    Iso = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Scales")]
public class ScaleSeriesBenchmarks {
    private Seq<string> _labels = [];
    private ScaleSeries? _series;

    [Params(32, 2_048)]
    public int Details { get; init; }

    [ParamsAllValues]
    public ScaleRegime Standard { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _series = Standard switch {
            ScaleRegime.Architectural => ScaleSeries.Architectural,
            ScaleRegime.Engineering => ScaleSeries.Engineering,
            ScaleRegime.Iso => ScaleSeries.Iso5455,
        };
        Seq<string> notation = _series.Members.Choose(_series.Notation).Strict();
        _labels = toSeq(Range(0, Details)).Map(index => notation[index % notation.Count]).Strict();
        Verify();
    }

    [Benchmark]
    public Seq<DrawingScale> Read() => _labels.Choose(ProceduralFixtures.Required(_series).Read).Strict();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Read), Details, Read().Count);
}
