using System.ComponentModel;
using System.Globalization;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A name an arch goes by at one rise of its construction, as a share of the span. Two names at one rise name one curve. A name without a source only says how high the arch stands")]
public sealed record ArchName(string Title, double Rise = 0d) {
    private const CompareOptions Loose = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.IgnoreSymbols;

    private static readonly CompareInfo s_letters = CultureInfo.GetCultureInfo("fa").CompareInfo;

    private static readonly Lazy<Seq<(ArchName Name, ArchShape Shape)>> s_all = new(static () => toSeq(ArchType.Items).Bind(Shaped).Strict());

    public Option<string> Persian { get; init; }

    [Description("Other names and spellings, in any letters")]
    public Seq<string> Spellings { get; init; }

    public Option<ArchSource> Source { get; init; }

    public static Seq<(ArchName Name, ArchShape Shape)> All => s_all.Value;

    private static Seq<(ArchName Name, ArchShape Shape)> Shaped(ArchType type) {
        ArchShape own = ArchShape.First(type);
        return (type.Names.Exists(name => name.Rise == own.Rise)
            ? type.Names.Map(name => name.Rise == own.Rise ? name with { Spellings = name.Spellings.Add(type.Title) } : name)
            : new ArchName(type.Title, own.Rise).Cons(type.Names))
            .Map(name => (name, own.Taking(type, name.Rise)));
    }

    // --- [SEARCH]

    [Description("Arches whose name holds every word, in Persian or Latin letters, the closest first. Hyphens, spaces, vowel marks and Arabic forms of a letter make no difference")]
    public static Seq<(ArchName Name, ArchShape Shape)> Search(string text) {
        Seq<string> words = toSeq(text.Split(default(char[]), StringSplitOptions.RemoveEmptyEntries));
        return toSeq(All.Choose(row => row.Name.Rank(text, words).Map(rank => (Row: row, Rank: rank)))
            .OrderBy(static found => found.Rank)).Map(static found => found.Row).Strict();
    }

    private Option<int> Rank(string text, Seq<string> words)
        => toSeq((Title.Cons(Persian.ToSeq()) + Spellings)
            .Filter(spelling => words.ForAll(word => s_letters.IndexOf(spelling, word, Loose) >= 0))
            .Map(spelling => (s_letters.Compare(spelling, text, Loose), s_letters.IsPrefix(spelling, text, Loose)) switch {
                (0, _) => 0,
                (_, true) => 1,
                (_, false) => 2,
            }).Order()).Head;
}
