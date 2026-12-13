using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StandardNameRegime {
    Delimited = 0,
    Positional = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class StandardNameBenchmarks {
    private const int Names = 1_024;
    private static readonly Seq<string> s_designators = ["A", "S", "M", "E", "P", "C", "AD", "SF", "ME", "EP"];
    private NamingStandard? _standard;
    private ImmutableArray<string> _texts = [];
    private ulong _expected;

    [ParamsAllValues]
    public StandardNameRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (NamingStandard standard, Func<int, StandardName> named) = Regime switch {
            StandardNameRegime.Delimited => (NamingStandard.Iso19650, static (int index) => DraftingFixtures.Name(NamingStandard.Iso19650,
                "P1", "RSM", "Z1", $"L{DraftingFixtures.Number(index % 40, digits: 2)}", "DR", DraftingFixtures.Disciplines[index % DraftingFixtures.Disciplines.Count], DraftingFixtures.Number(index + 1))),
            StandardNameRegime.Positional => (NamingStandard.Uds, static (int index) => DraftingFixtures.Name(NamingStandard.Uds,
                s_designators[index % s_designators.Count], DraftingFixtures.Number(index % 10), DraftingFixtures.Number((index % 99) + 1, digits: 2))),
        };
        _standard = standard;
        _texts = [.. Enumerable.Range(0, Names).Select(index => named(index).Text)];
        _expected = Digest();
    }

    [Benchmark(OperationsPerInvoke = Names)]
    public int From() {
        NamingStandard standard = ProceduralFixtures.Required(_standard);
        int fields = 0;
        foreach (string text in _texts.AsSpan())
            fields += StandardName.From(standard, text).ThrowIfFail().Fields.Count;
        return fields;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Label, _expected, Digest());

    private string Label => $"StandardName.From {Regime}";

    private ulong Digest() =>
        DraftingFixtures.Digest(Label,
            from text in _texts
            let standard = ProceduralFixtures.Required(_standard)
            let name = StandardName.From(standard, text).ThrowIfFail()
            select string.Join('|', standard.Fields.Map(field => name.Fields.Find(field).IfNone(""))));
}
