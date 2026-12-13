using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StandardNameSeriesCase(int Sheets, int Series) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"sheets-{Sheets}-series-{Series}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class StandardNameSeriesBenchmarks {
    private Seq<(int Sheet, StandardName Number)> _ordered = [];
    private Seq<(int Sheet, StandardName Number)> _shuffled = [];
    private Seq<StandardName> _others = [];
    private (ulong Renumbered, ulong Positioned) _expected;

    [ParamsSource(nameof(Cases))]
    public StandardNameSeriesCase Case { get; init; } = Cases().First();

    public static IEnumerable<StandardNameSeriesCase> Cases()
        => from sheets in Seq(256, 16_384)
           from series in Seq(1, 12)
           select new StandardNameSeriesCase(sheets, series);

    [GlobalSetup]
    public void Prepare() {
        _ordered = toSeq(Range(0, Case.Sheets)).Map(index => (index, DraftingFixtures.Name(NamingStandard.Iso19650,
            "P1", "RSM", "Z1", "L01", "DR", DraftingFixtures.Disciplines[index % Case.Series], DraftingFixtures.Number(10 + (3 * (index / Case.Series)))))).Strict();
        _shuffled = toSeq(new DeterministicLcg(67u).Shuffle(_ordered.AsSpan()).Shuffled);
        _others = _ordered.Map(static entry => DraftingFixtures.Name(NamingStandard.Iso19650, "P2", "RSM", "Z1", "L01", "DR", "X", DraftingFixtures.Number(entry.Sheet + 1))).Strict();
        _expected = Digests();
    }

    [Benchmark]
    public Seq<(int Sheet, StandardName Number)> Renumber() => StandardName.Renumber(_ordered, _others).ThrowIfFail();

    [Benchmark]
    public Seq<(int Sheet, int Ordinal, int Count)> Positions() => StandardName.Positions(_shuffled).Strict();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.ToString(), _expected, Digests());

    private (ulong Renumbered, ulong Positioned) Digests() {
        Seq<(int Sheet, int Ordinal, int Count)> positions = Positions();
        DigestValidator.Require(Case.ToString(), positions.Count == Case.Sheets && positions.ForAll(static position => position.Ordinal >= 1 && position.Ordinal <= position.Count));
        return (DraftingFixtures.Digest(Case.ToString(), Renumber().Map(static entry => entry.Number.Text)),
            DraftingFixtures.Digest(Case.ToString(), positions.Map(static position => string.Create(CultureInfo.InvariantCulture, $"{position.Sheet} {position.Ordinal}/{position.Count}"))));
    }
}
