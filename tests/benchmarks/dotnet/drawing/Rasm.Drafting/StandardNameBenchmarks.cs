using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class StandardNameBenchmarks {
    private const int FirstNumber = 100;

    private Seq<(int Sheet, StandardName Number)> _sheets = [];
    private Seq<(int Sheet, StandardName Number)> _selected = [];
    private Seq<StandardName> _unchanged = [];
    private ulong _renumberedDigest;
    private ulong _positionsDigest;

    [Params(48, 288, 1_152)]
    public int Sheets { get; init; }

    [Params(1, 12)]
    public int Series { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (int Sheet, StandardName Number)[] issued = [
            .. Enumerable.Range(0, Sheets).Select(sheet => (
                sheet, StandardName.From(NamingStandard.Iso19650,
                    string.Create(CultureInfo.InvariantCulture, $"CAMPUS-DES-ZZ-L01-DR-{Discipline.Items[sheet % Series].Key}-{FirstNumber + 3 * (sheet / Series):D4}"))
                    .ThrowIfFail())),
        ];
        _sheets = toSeq(new DeterministicLcg(DeterministicLcg.DefaultSeed).Shuffle<(int Sheet, StandardName Number)>(issued).Shuffled);
        int edited = Sheets / 2;
        _selected = _sheets.Filter(entry => entry.Sheet < edited).Strict();
        _unchanged = _sheets.Filter(entry => entry.Sheet >= edited).Map(static entry => entry.Number).Strict();
        Seq<(int Sheet, StandardName Number)> renumbered = Renumber();
        _renumberedDigest = DigestValidator.HashSpan<int>([.. renumbered.Map(static entry => entry.Sheet), .. renumbered.Map(static entry => entry.Number.Text.Length)]);
        Seq<(int Sheet, int Ordinal, int Count)> positions = Positions();
        _positionsDigest = DigestValidator.HashSpan<int>([.. positions.Bind(static entry => Seq(entry.Sheet, entry.Ordinal, entry.Count))]);
        VerifyRenumber();
        VerifyPositions();
    }

    [Benchmark]
    public Seq<(int Sheet, StandardName Number)> Renumber() => StandardName.Renumber(_selected, _unchanged).ThrowIfFail().Strict();

    [Benchmark]
    public Seq<(int Sheet, int Ordinal, int Count)> Positions() => StandardName.Positions(_sheets).Strict();

    [GlobalCleanup(Target = nameof(Renumber))]
    public void VerifyRenumber() {
        Seq<(int Sheet, StandardName Number)> renumbered = Renumber();
        NameField sequence = NamingStandard.Iso19650.Fields[^1];
        HashSet<StandardName> reserved = toHashSet(_unchanged);
        DigestValidator.Require(nameof(Renumber),
            renumbered.Map(static entry => entry.Sheet).SequenceEqual(_selected.Map(static entry => entry.Sheet))
            && renumbered.ForAll(entry => !reserved.Contains(entry.Number))
            && Enumerable.Range(0, Series).All(series => renumbered
                .Where(entry => entry.Sheet % Series == series)
                .Select(entry => entry.Number.Find(sequence))
                .SequenceEqual(Enumerable.Range(FirstNumber, _selected.Count / Series)
                    .Select(static number => Some(number.ToString("D4", CultureInfo.InvariantCulture))))));
        DigestValidator.RequireEqual(nameof(Renumber), _renumberedDigest,
            DigestValidator.HashSpan<int>([.. renumbered.Map(static entry => entry.Sheet), .. renumbered.Map(static entry => entry.Number.Text.Length)]));
    }

    [GlobalCleanup(Target = nameof(Positions))]
    public void VerifyPositions() {
        Seq<(int Sheet, int Ordinal, int Count)> positions = Positions();
        DigestValidator.RequireEqual(nameof(Positions), Sheets, positions.Count);
        DigestValidator.RequireEqual(nameof(Positions), Sheets, positions.Map(static entry => entry.Sheet).Distinct().Count());
        DigestValidator.Require(nameof(Positions), positions.ForAll(entry =>
            entry.Sheet >= 0 && entry.Sheet < Sheets && entry.Ordinal == entry.Sheet / Series + 1 && entry.Count == Sheets / Series));
        DigestValidator.RequireEqual(nameof(Positions), _positionsDigest,
            DigestValidator.HashSpan<int>([.. positions.Bind(static entry => Seq(entry.Sheet, entry.Ordinal, entry.Count))]));
    }
}
