using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NamingCase(NamingStandard Standard, string Broken, Func<Discipline, int, int, string> Format) {
    public override string ToString() => Standard.Name.ToLowerInvariant().Replace(' ', '-');
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class NamingStandardBenchmarks {
    private const int BatchSize = 256;

    private NamingStandard _standard = NamingStandard.Uds;
    private ImmutableArray<string> _names = [];
    private int _expectedCharacters;

    [ParamsSource(nameof(Cases))]
    public NamingCase Case { get; init; } = Cases.First();

    public static IEnumerable<NamingCase> Cases
        => [
            new(NamingStandard.Uds, "A-1O1", static (discipline, sheetType, ordinal) => int.IsEvenInteger(ordinal)
                ? string.Create(CultureInfo.InvariantCulture, $"{discipline.Key}-{sheetType}{ordinal:D2}-R{ordinal % 9 + 1}")
                : string.Create(CultureInfo.InvariantCulture, $"{discipline.Key}-{sheetType}{ordinal:D2}")),
            new(NamingStandard.Iso19650, "CAMPUS-DES-ZZ-01-DR-A-10A",
                static (discipline, sheetType, ordinal) => string.Create(CultureInfo.InvariantCulture, $"CAMPUS-DES-ZZ-{sheetType:D2}-DR-{discipline.Key}-{ordinal:D4}")),
            new(NamingStandard.Iso13567, "A-WALL01P-N!bad", static (discipline, sheetType, ordinal) => int.IsEvenInteger(ordinal)
                ? string.Create(CultureInfo.InvariantCulture, $"{discipline.Key}-WALL{sheetType:D2}P-N{ordinal:D2}--A1101DETAIL{ordinal:D2}")
                : string.Create(CultureInfo.InvariantCulture, $"{discipline.Key}-WALL{sheetType:D2}P-N{ordinal:D2}--")),
            new(NamingStandard.Ncs, "A-WALL-FULL-Q", static (discipline, _, ordinal) => int.IsEvenInteger(ordinal)
                ? string.Create(CultureInfo.InvariantCulture, $"{discipline.Key}-WALL-FULL-P{ordinal:D3}-N")
                : string.Create(CultureInfo.InvariantCulture, $"{discipline.Key}-WALL-FULL-N")),
        ];

    [GlobalSetup]
    public void Prepare() {
        _standard = Case.Standard;
        string[] generated = [
            .. Enumerable.Range(0, BatchSize).Select(index =>
                Case.Format(Discipline.Items[index % Discipline.Items.Count], index % 6 + 1, index % 90 + 1)),
        ];
        _names = new DeterministicLcg(DeterministicLcg.DefaultSeed).Shuffle<string>(generated).Shuffled;
        _expectedCharacters = _names.Sum(static name => name.Length);
        DigestValidator.Require(nameof(Parse), StandardName.From(_standard, Case.Broken).IsFail);
        Verify();
    }

    [Benchmark(OperationsPerInvoke = BatchSize)]
    public int Parse() {
        int characters = 0;
        foreach (string text in _names.AsSpan())
            characters += StandardName.From(_standard, text).ThrowIfFail().Text.Length;

        return characters;
    }

    [GlobalCleanup]
    public void Verify() {
        DigestValidator.RequireEqual(nameof(Parse), _expectedCharacters, Parse());
        DigestValidator.Require(nameof(Parse), _names.All(name =>
            StandardName.From(_standard, name).Match(Succ: parsed => string.Equals(parsed.Text, name, StringComparison.Ordinal), Fail: static _ => false)));
    }
}
