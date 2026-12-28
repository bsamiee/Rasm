using Rasm.Drafting.Naming;
using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed record NamingSchema(NamingStandard Standard, string Broken, Func<string, int, int, string> Format) {
    public override string ToString() => Standard.Name.Replace(' ', '-');
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class NamingStandardBenchmarks {
    private const int BatchSize = 256;

    private NamingStandard _standard = NamingStandard.Uds;
    private ImmutableArray<string> _names = [];
    private int _expectedCharacters;

    [ParamsSource(nameof(Schemas))]
    public NamingSchema Schema { get; init; } = Schemas.First();

    public static IEnumerable<NamingSchema> Schemas
        => [
            new(NamingStandard.Uds, "A-1O1", static (discipline, sheetType, ordinal) => int.IsEvenInteger(ordinal)
                ? string.Create(CultureInfo.InvariantCulture, $"{discipline}-{sheetType}{ordinal:D2}-R{ordinal % 9 + 1}")
                : string.Create(CultureInfo.InvariantCulture, $"{discipline}-{sheetType}{ordinal:D2}")),
            new(NamingStandard.Iso19650, "CAMPUS-DES-ZZ-01-DR-A-10A",
                static (discipline, sheetType, ordinal) => string.Create(CultureInfo.InvariantCulture, $"CAMPUS-DES-ZZ-{sheetType:D2}-DR-{discipline}-{ordinal:D4}")),
        ];

    [GlobalSetup]
    public void Prepare() {
        _standard = Schema.Standard;
        string[] generated = [
            .. Enumerable.Range(0, BatchSize).Select(index =>
                Schema.Format(NamingStandard.Disciplines[index % NamingStandard.Disciplines.Count].Code, index % 6 + 1, index % 90 + 1)),
        ];
        _names = new DeterministicLcg(DeterministicLcg.DefaultSeed).Shuffle(generated).Shuffled;
        _expectedCharacters = _names.Sum(static name => name.Length);
        DigestValidator.Require(nameof(Parse), StandardName.From(_standard, Schema.Broken).IsFail);
        Verify();
    }

    [Benchmark(OperationsPerInvoke = BatchSize)]
    public int Parse() => _names.Sum(text => StandardName.From(_standard, text).ThrowIfFail().Text.Length);

    [GlobalCleanup]
    public void Verify() {
        int mandatory = _standard.Fields.Count(static field => field.Required);
        DigestValidator.RequireEqual(nameof(Parse), _expectedCharacters, Parse());
        DigestValidator.Require(nameof(Parse), _names.All(name => StandardName.From(_standard, name).Exists(parsed =>
            string.Equals(parsed.Text, name, StringComparison.Ordinal)
            && parsed.Fields.Count >= mandatory
            && parsed.Fields.ForAll(static entry => entry.Value.Length > 0)
            && StandardName.Validated(_standard, toHashMap(parsed.Fields.Map(static entry => (entry.Field.Key, entry.Value)))).Exists(rebuilt => string.Equals(rebuilt.Text, name, StringComparison.Ordinal)))));
    }
}
