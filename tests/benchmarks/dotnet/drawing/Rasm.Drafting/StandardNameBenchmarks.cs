using System.Collections.Generic;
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
    private (int Count, ulong Names) _expected;

    [ParamsAllValues]
    public StandardNameRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        NamingStandard standard = Regime switch {
            StandardNameRegime.Delimited => NamingStandard.Iso19650,
            StandardNameRegime.Positional => NamingStandard.Uds,
        };
        Seq<StandardName> names = toSeq(Range(0, Names)).Map(index => DraftingFixtures.Name(standard, Regime switch {
            StandardNameRegime.Delimited => ["P1", "RSM", "Z1", $"L{DraftingFixtures.Number(index % 40, digits: 2)}", "DR", DraftingFixtures.Disciplines[index % DraftingFixtures.Disciplines.Count], DraftingFixtures.Number(index + 1)],
            StandardNameRegime.Positional => [s_designators[index % s_designators.Count], DraftingFixtures.Number(index % 10), DraftingFixtures.Number((index % 99) + 1, digits: 2)],
        })).Strict();
        _standard = standard;
        _texts = [.. names.Map(static name => name.Text)];
        _expected = (names.Sum(static name => name.Fields.Count), Digest(names));
        Verify();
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
    public void Verify() {
        NamingStandard standard = ProceduralFixtures.Required(_standard);
        DigestValidator.RequireEqual(Label, _expected, (From(), Digest(_texts.Select(text => StandardName.From(standard, text).ThrowIfFail()))));
    }

    private string Label => $"StandardName.From {Regime}";

    private ulong Digest(IEnumerable<StandardName> names)
        => DraftingFixtures.Digest(Label, names.Select(static name => string.Join('|',
            name.Standard.Fields.Choose(field => name.Fields.Find(field).Map(value => $"{field.Key}={value}")))));
}
