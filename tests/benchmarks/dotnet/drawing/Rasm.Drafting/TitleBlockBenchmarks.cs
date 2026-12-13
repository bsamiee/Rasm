using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("TitleBlocks")]
public class TitleBlockBenchmarks {
    private static readonly Seq<(TitleFormat Format, string Text)> s_entries = [(TitleFormat.Revision, "C"), (TitleFormat.Date, "2026-12-10")];
    private Seq<TitleField> _fields = [];
    private HashMap<TitleField, string> _entries = [];
    private ulong _expected;

    [Params(8, 40)]
    public int Fields { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _fields = (toSeq(TitleField.Iso7200.Items).Map(static TitleField (field) => field)
                + Seq<TitleField>(TitleField.Custom.ProjectName, TitleField.Custom.Client, TitleField.Custom.Checker)
                + toSeq(Range(1, Fields)).Map(static TitleField (index) => TitleField.Custom.Validated(string.Create(CultureInfo.InvariantCulture, $"Attribute {index}"), mandatory: false, TitleFormat.Text).ThrowIfFail()))
            .Take(Fields).Strict();
        _entries = toHashMap(_fields.Map(static (field, index) => (Field: field, Filled: field.Mandatory || index % 2 is 0))
            .Filter(static slot => slot.Filled)
            .Map(static slot => (slot.Field, s_entries.Find(entry => entry.Format.Equals(slot.Field.Format)).Map(static entry => entry.Text).IfNone(() => $"{slot.Field.Name} entry"))));
        _expected = Digest(Validated());
    }

    [Benchmark]
    public TitleBlock Validated() => TitleBlock.Validated(_fields, RevisionAlphabet.Iso, _entries).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Label, _expected, Digest(Validated()));

    private string Label => string.Create(CultureInfo.InvariantCulture, $"TitleBlock.Validated {Fields} fields");

    private ulong Digest(TitleBlock block) {
        DigestValidator.Require(Label, block.Values.Count == _entries.Count && block.Values.Count < _fields.Count);
        return DraftingFixtures.Digest(Label, block.Values.AsIterable().Map(static pair => $"{pair.Key.Name}={pair.Value}").OrderBy(static text => text, StringComparer.Ordinal));
    }
}
