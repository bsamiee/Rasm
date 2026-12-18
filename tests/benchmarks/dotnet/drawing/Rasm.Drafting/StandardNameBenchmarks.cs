using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Naming")]
public class StandardNameBenchmarks {
    private const int FirstNumber = 100;

    private Seq<(int Sheet, StandardName Number)> _sheets;
    private Seq<(int Sheet, StandardName Number)> _selected;
    private Seq<StandardName> _unchanged;
    private Seq<StandardName> _reserved;
    private Seq<(int Sheet, StandardName Number)> _expected;
    private Seq<(int Index, string Text)> _conflicts;
    private ulong _positionsDigest;

    [Params(48, 288, 1_152)]
    public int Sheets { get; init; }

    [Params(1, 12)]
    public int Series { get; init; }

    [GlobalSetup]
    public void Prepare() {
        StandardName Number(int sheet, int ordinal)
            => StandardName.From(NamingStandard.Iso19650,
                string.Create(CultureInfo.InvariantCulture, $"CAMPUS-DES-ZZ-L01-DR-{Discipline.Items[sheet % Series].Key}-{FirstNumber + ordinal:D4}")).ThrowIfFail();

        _sheets = toSeq(new DeterministicLcg(DeterministicLcg.DefaultSeed).Shuffle<(int Sheet, StandardName Number)>([
            .. Enumerable.Range(0, Sheets).Select(sheet => (sheet, Number(sheet, 3 * (sheet / Series)))),
        ]).Shuffled);
        _selected = _sheets.Filter(entry => entry.Sheet < Sheets / 2).Strict();
        _unchanged = _sheets.Filter(entry => entry.Sheet >= Sheets / 2).Map(static entry => entry.Number).Strict();
        _expected = toSeq(_selected.Index().GroupBy(entry => entry.Item.Sheet % Series)
            .SelectMany(group => group.Select((entry, ordinal) => (entry.Index, entry.Item.Sheet, Number: Number(entry.Item.Sheet, ordinal))))
            .OrderBy(static entry => entry.Index).Select(static entry => (entry.Sheet, entry.Number))).Strict();
        _reserved = toSeq(Enumerable.Range(0, Series)).Map(series => Number(series, 1)).Strict();
        _conflicts = toSeq(_expected.Index().Where(entry => _reserved.Exists(entry.Item.Number.Equals)).Select(static entry => (entry.Index, entry.Item.Number.Text))).Strict();
        DigestValidator.RequireEqual(nameof(Conflicts), Series, _conflicts.Count);
        _positionsDigest = DigestValidator.HashSpan<(int, int, int)>([.. Positions()]);
        Verify();
    }

    [Benchmark]
    public Seq<(int Sheet, StandardName Number)> Renumber() => StandardName.Renumber(_selected, _unchanged).ThrowIfFail().Strict();

    [Benchmark]
    public Fin<Seq<(int Sheet, StandardName Number)>> Conflicts() => StandardName.Renumber(_selected, _reserved);

    [Benchmark]
    public Seq<(int Sheet, int Ordinal, int Count)> Positions() => StandardName.Positions(_sheets).Strict();

    [GlobalCleanup]
    public void Verify() {
        DigestValidator.RequireEqual(nameof(Renumber), _expected, Renumber());
        DigestValidator.Require(nameof(Conflicts), Conflicts().Match(
            Succ: static _ => false,
            Fail: error => error.Count == Series && error.AsIterable()
                .Choose(static leaf => leaf is DraftingReason.NumberTaken fault ? Some((fault.Index, fault.Number.Text)) : None).ToSeq() == _conflicts));
        Seq<(int Sheet, int Ordinal, int Count)> positions = Positions();
        DigestValidator.Require(nameof(Positions), positions.Count == Sheets && positions.Map(static entry => entry.Sheet).ToImmutableHashSet().Count == Sheets
            && positions.ForAll(entry => entry.Sheet >= 0 && entry.Sheet < Sheets && entry.Ordinal == entry.Sheet / Series + 1 && entry.Count == Sheets / Series));
        DigestValidator.RequireEqual(nameof(Positions), _positionsDigest, DigestValidator.HashSpan<(int, int, int)>([.. positions]));
    }
}
