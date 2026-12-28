using System.ComponentModel;
using System.Globalization;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SourceKind {
    Treatise,
    Handbook,
    Study,
    Notes,
}

[SmartEnum]
[Description("Where a construction is published. Notes retell a builder's or a teacher's method without naming the page it comes from")]
public sealed partial class ArchSource {
    public int Year { get; }
    public SourceKind Kind { get; }
    public string Citation { get; }

    // --- [PERSIAN]

    public static readonly ArchSource Kashani = new(1427, SourceKind.Treatise, "Ghiyath al-Din Jamshid Kashani, Miftah al-hisab, book 4, chapter 9");
    public static readonly ArchSource Forutan = new(2007, SourceKind.Notes, "Manuchehr Forutan, The dome in Iranian architecture");
    public static readonly ArchSource PlanPajuhesh = new(2009, SourceKind.Notes, "Plan-Pajuhesh, Drawing vaults and arches");
    public static readonly ArchSource ParsiForum = new(2009, SourceKind.Notes, "P30Parsi forum, The chamaneh arch");
    public static readonly ArchSource Memarian = new(2012, SourceKind.Handbook, "Gholamhossein Memarian, Memari-ye Irani: Niyaresh, drawn by Hayaty, Shahriyari and Moradi in 2025");
    public static readonly ArchSource Artair = new(2013, SourceKind.Notes, "Artair, Drawing the kinds of arches");
    public static readonly ArchSource Izadpanah = new(2015, SourceKind.Study, "Farzin Izadpanah, A suspension: using conic sections in Persian arch structures, figure 1");
    public static readonly ArchSource Kheshtazin = new(2026, SourceKind.Notes, "Kheshtazin Fam, Drawing Persian arches: panj-o-haft and shabdari, six compass drawings");
    public static readonly ArchSource PersianWikipedia = new(2026, SourceKind.Notes, "Persian Wikipedia, Taq, which follows Mohammad Karim Pirnia, Taq-ha va chafd-ha, edited by Zohreh Bozorgmehri");

    // --- [WESTERN]

    public static readonly ArchSource Villard = new(1235, SourceKind.Treatise, "Villard de Honnecourt, album of drawings, read by Viollet-le-Duc under Ogive");
    public static readonly ArchSource Frezier = new(1737, SourceKind.Treatise, "Amédée-François Frézier, La théorie et la pratique de la coupe des pierres, volume 2, book 4");
    public static readonly ArchSource Bloxam = new(1841, SourceKind.Handbook, "Matthew Holbeche Bloxam, The principles of Gothic ecclesiastical architecture, 4th edition, chapter 2");
    public static readonly ArchSource Viollet = new(1863, SourceKind.Handbook, "Eugène Viollet-le-Duc, Dictionnaire raisonné de l'architecture française, under Arc and Ogive");
    public static readonly ArchSource Parker = new(1882, SourceKind.Handbook, "John Henry Parker, A concise glossary of terms used in Grecian, Roman, Italian, and Gothic architecture, under Arch");
    public static readonly ArchSource Bond = new(1905, SourceKind.Handbook, "Francis Bond, Gothic architecture in England, pages 258 to 268");
    public static readonly ArchSource Barbier = new(1973, SourceKind.Handbook, "Maurice Barbier, Grand dictionnaire terminologique of the Office québécois de la langue française, under arc infléchi");
}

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

    [Description("Arches whose name holds every word, in Persian or Latin letters, the closest first. A name several arches share finds the best and oldest source first, in the order of SourceKind. Hyphens, spaces, vowel marks and Arabic forms of a letter make no difference")]
    public static Seq<(ArchName Name, ArchShape Shape)> Search(string text) {
        Seq<string> words = toSeq(text.Split(default(char[]), StringSplitOptions.RemoveEmptyEntries)).Filter(static word => word.Any(char.IsLetterOrDigit)).Strict();
        return words.IsEmpty ? [] : toSeq(All.Choose(row => row.Name.Rank(text, words).Map(rank => (Row: row, Rank: rank)))
            .OrderBy(static found => found.Rank)
            .ThenBy(static found => found.Row.Name.Source.Map(static source => (source.Kind, source.Year)).IfNone((SourceKind.Notes, int.MaxValue))))
            .Map(static found => found.Row).Strict();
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
