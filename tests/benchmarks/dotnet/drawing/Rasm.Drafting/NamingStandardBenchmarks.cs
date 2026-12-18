using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NamingSchema(NamingStandard Standard, string Broken, Func<Discipline, int, int, string> Format) {
    public override string ToString() => Standard.Name.Replace(' ', '-');
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class NamingStandardBenchmarks {
    private const int BatchSize = 256;

    private NamingStandard _standard = NamingStandard.Uds;
    private ImmutableArray<string> _names = [];
    private int _expectedCharacters;
    private ulong _expectedDigest;

    [ParamsSource(nameof(Schemas))]
    public NamingSchema Schema { get; init; } = Schemas.First();

    public static IEnumerable<NamingSchema> Schemas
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
                : $"{discipline.Key}-WALL-FULL-N"),
        ];

    [GlobalSetup]
    public void Prepare() {
        _standard = Schema.Standard;
        string[] generated = [
            .. Enumerable.Range(0, BatchSize).Select(index =>
                Schema.Format(Discipline.Items[index % Discipline.Items.Count], index % 6 + 1, index % 90 + 1)),
        ];
        _names = new DeterministicLcg(DeterministicLcg.DefaultSeed).Shuffle<string>(generated).Shuffled;
        _expectedCharacters = _names.Sum(static name => name.Length);
        _expectedDigest = BatchDigest();
        DigestValidator.Require(nameof(Parse), StandardName.From(_standard, Schema.Broken).IsFail);
        Verify();
    }

    [Benchmark(OperationsPerInvoke = BatchSize)]
    public int Parse() => _names.Sum(text => StandardName.From(_standard, text).ThrowIfFail().Text.Length);

    [GlobalCleanup]
    public void Verify() {
        int mandatory = _standard.Fields.Count(static field => field.Obligation is Obligation.Mandatory);
        DigestValidator.RequireEqual(nameof(Parse), _expectedCharacters, Parse());
        DigestValidator.RequireEqual(nameof(Parse), _expectedDigest, BatchDigest());
        DigestValidator.Require(nameof(Parse), _names.All(name => StandardName.From(_standard, name).Exists(parsed =>
            string.Equals(parsed.Text, name, StringComparison.Ordinal)
            && parsed.Fields.Count >= mandatory
            && parsed.Fields.ForAll(static entry => entry.Value.Length > 0)
            && StandardName.Validated(_standard, toHashMap(parsed.Fields)).Exists(rebuilt => string.Equals(rebuilt.Text, name, StringComparison.Ordinal)))));
    }

    private ulong BatchDigest()
        => DigestValidator.HashSpan<int>([.. _names.SelectMany(name => {
            StandardName parsed = StandardName.From(_standard, name).ThrowIfFail();
            return (int[])[parsed.Text.Length, parsed.Fields.Count];
        })]);
}
