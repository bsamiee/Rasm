using System.ComponentModel;
using System.Text;
using Rasm.ClangSharp;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Materials.Designs;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Material a search can find")]
public closed record MaterialCandidate(string Title, Option<Appearance> Appearance) {
    public sealed record Preset(MaterialRecord Record, MaterialPreset Look) : MaterialCandidate(Look.Title, Look.Appearance);

    public sealed record Chain(string Name, MaterialChain Stages) : MaterialCandidate(Stages.Title, Stages.Appearance);

    [Description("Material of the caller, as one of a model or of a person's own folder")]
    public sealed record Own(string Id, string Title) : MaterialCandidate(Title, None) {
        [Description("Other words it is found by, as tags, a note or the name of its folder")]
        public Seq<string> Terms { get; init; }

        [Description("Text of its design, none for a material that has a name alone")]
        public Option<string> Design { get; init; }
    }

    [Description("What it does in a design, none for a material of the caller")]
    public Option<material_role> Role => this switch { Preset { Record.Role: var role } => role, Chain { Stages.Role: var role } => Some(role), Own => None };

    [Description("The material as a design to edit, save and form")]
    public Fin<MaterialDesign> Open(MaterialLibrary? library = null)
        => this switch {
            Preset { Record: var record, Look: var look } => MaterialDesign.Of(record, look, library),
            Chain { Name: var chain } => MaterialDesign.Of(MaterialEdit.Chain(chain), library),
            Own { Title: var title, Design: var text } => text.ToFin(Fault.Of(MaterialReason.Missing, title)).Bind(held => MaterialDesign.Read(held, library)),
        };

    [Description("Every preset a design can be laid from and every chain, what forms a body before what is laid over one")]
    public static Seq<MaterialCandidate> Of(MaterialListing listing)
        => toSeq((listing.Records.Bind(static record => record.Role.ToSeq().Bind(role => record.Presets.Map(look => (Role: role, Material: (MaterialCandidate)new Preset(record, look)))))
                + toSeq(listing.Chains).Map(static chain => (chain.Value.Role, Material: (MaterialCandidate)new Chain(chain.Key, chain.Value))))
            .OrderBy(static row => row.Role is not material_role.substance).Select(static row => row.Material)).Strict();
}

// --- [ANSWERS]

public enum MaterialFact {
    [Description("Title, synonym or term of the material")] Name,
    [Description("Preset a part of it stands on, as a bond, or the name of an entry")] Look,
    [Description("Wear or finish laid over it to answer the word, as rain on slate")] Layer,
    [Description("Title of a control or part it has")] Control,
    [Description("Where its values come from")] Source,
    [Description("Sentence that explains a control")] Meaning,
}

[Description("Why a material was found")]
public closed record MaterialClue {
    public sealed record Told(
        MaterialFact Fact, [property: Description("As a person reads it")] string Text,
        [property: Description("Where it stands in the design of the match, empty for the match as a whole")] string Place) : MaterialClue;

    [Description("Words that name a color it has")]
    public sealed record Colored(Unicolour Named, ColorDifference Difference) : MaterialClue;

    [Description("How close it is to the picture or palette asked for")]
    public sealed record Alike(AppearanceDifference Difference) : MaterialClue;

    [Description("Words of the search it answers, none for a picture or palette")]
    public Seq<string> Words { get; init; }
}

[Description("What answers one word")]
internal sealed record MaterialAnswer(MaterialClue Clue, [property: Description("1 where the word names the material")] double Worth);

[Description("What some words find among a list of materials")]
internal sealed record MaterialAnswers(
    [property: Description("How far each word narrows the list, 0 for one that only joins others")] Seq<double> Weights,
    [property: Description("By number in the list, an answer or none for each word. The design holds every layer that answers one")]
    HashMap<int, (Option<string> Design, Seq<Option<MaterialAnswer>> Words)> Found) {
    internal static MaterialAnswers Empty { get; } = new([], []);

    internal Option<HashMap<int, int>> Places { get; init; }

    internal Option<string> Design(int material) => Found.Find(material).Bind(static row => row.Design);

    internal Option<MaterialAnswer> Answer(int material, int word)
        => from place in Places.Match(Some: places => places.Find(word), None: () => Some(word))
           from row in Found.Find(material)
           from answer in row.Words.At(place).Bind(identity)
           select answer;
}

public sealed record MaterialMatch(MaterialCandidate Material, [property: Description("Share of the search it answers, 0 to 1")] double Score) {
    [Description("Design with the layers that answer a word, none where the material answers as it is")]
    public Option<string> Design { get; init; }

    [Description("Strongest reason first")]
    public Seq<MaterialClue> Why { get; init; }

    [Description("Words it leaves unanswered. Words nothing answers are among them")]
    public Seq<string> Missed { get; init; }

    [Description("What was found as a design to edit, save and form, with the layers that answer a word")]
    public Fin<MaterialDesign> Open(MaterialLibrary? library = null) => Design.Match(Some: text => MaterialDesign.Read(text, library), None: () => Material.Open(library));
}

// --- [SEARCH]

[Description("What a person asks for by words, by a picture or by colors, in any mix")]
public sealed record MaterialSearch {
    private sealed record Reading(Option<string> Design, Seq<Option<MaterialAnswer>> Words);

    private static readonly Func<string, Option<Unicolour>> s_named = memoUnsafe(static (string name) =>
        Optional(Xkcd.FromName(name)) || Optional(Css.FromName(name)) || Optional(IsccNbs.FromName(name)));

    public string Words { get; init; } = "";

    public Option<Appearance> Look { get; init; }

    [Description("What counts in a comparison. A word that names a color is compared under the same light")]
    public AppearanceSearch Likeness { get; init; } = AppearanceSearch.Default;

    [Description("What a color it has is worth where a word names one, beside 1 for a material of that name")]
    public double ColorWorth { get; init; } = 0.75d;

    [Description("How far a color may be from one a word names, 1 for the usual distance between two unrelated materials. A name stands for a range, as ochre for every fired clay near it")]
    public float ColorReach { get; init; } = 1.5f;

    [Description("Materials that answer the most of what narrows the list, best first. One whose look is not known yet stays, with what its words are worth")]
    internal Fin<Seq<MaterialMatch>> Rank(
        Seq<MaterialCandidate> materials, [Description("What words find in the list, one answer for each run between white space")] Func<string, Fin<MaterialAnswers>> answered,
        [Description("Those a person can be shown, the whole list where nothing says. One left out keeps none of the others from being the closest")] Func<MaterialCandidate, bool>? among = null) {
        Seq<string> words = toSeq(Words.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).Strict();
        Seq<(int Index, MaterialCandidate Material)> offered = materials.Map(static (material, index) => (Index: index, Material: material))
            .Filter(row => among is null || among(row.Material)).Strict();
        Seq<(int Index, Appearance Look)> seen = offered.Choose(static row => row.Material.Appearance.Map(look => (row.Index, Look: look))).Strict();
        HashMap<int, HashMap<int, MaterialAnswer>> colors = toHashMap(Runs(words).Bind(run => {
            HashMap<int, MaterialAnswer> near = Near(run.Color, seen);
            return toSeq(Range(run.First, run.Count)).Map(word => (word, near));
        }));
        Seq<int> spoken = toSeq(Range(0, words.Count)).Filter(word => !colors.ContainsKey(word)).Strict();
        return from laid in answered(string.Join(' ', words))
               from bare in colors.IsEmpty ? laid : answered(string.Join(' ', spoken.Map(word => words[word])))
               select Joined(offered, words, colors, laid, bare with { Places = toHashMap(spoken.Map(static (word, place) => (word, place))) },
                   Look.Map(look => toHashMap(Likeness.Rank(look, seen, static row => row.Look).Map(static row => (row.Item.Index, row.Difference)))).IfNone([]));
    }

    private Seq<MaterialMatch> Joined(
        Seq<(int Index, MaterialCandidate Material)> offered, Seq<string> words, HashMap<int, HashMap<int, MaterialAnswer>> colors, MaterialAnswers laid, MaterialAnswers bare,
        HashMap<int, AppearanceDifference> likeness) {
        double whole = double.Log(1d + offered.Count);
        Seq<(MaterialCandidate Material, int Index, Reading Bare, Reading Laid)> rows = offered.Map(row => (
            row.Material, row.Index,
            Bare: new Reading(bare.Design(row.Index), words.Map((_, word) => Seen(row.Index, word)).Strict()),
            Laid: new Reading(laid.Design(row.Index), words.Map((_, word) => laid.Answer(row.Index, word)).Strict()))).Strict();
        Seq<int> reach = words.Map((_, word) => rows.Filter(row => row.Bare.Words[word].IsSome || row.Laid.Words[word].IsSome).Count).Strict();
        Seq<double> weights = words.Map((_, word) => (reach[word], colors.ContainsKey(word)) switch { (0, _) => 0d, (_, true) => whole, _ => laid.Weights[word] }).Strict();
        double total = weights.Sum(static weight => weight) + (Look.IsSome ? whole : 0d);
        Seq<(MaterialCandidate Material, int Index, Reading Read, Seq<int> Missed)> read = rows
            .Map(row => (row.Material, row.Index, Bare: (Read: row.Bare, Missed: Missed(row.Material, row.Bare)), Laid: (Read: row.Laid, Missed: Missed(row.Material, row.Laid))))
            .Map(static row => row.Bare.Missed.Count <= row.Laid.Missed.Count
                ? (row.Material, row.Index, row.Bare.Read, row.Bare.Missed)
                : (row.Material, row.Index, row.Laid.Read, row.Laid.Missed))
            .Filter(row => words.IsEmpty || row.Read.Words.Exists(static held => held.IsSome)).Strict();
        int fewest = read.Map(static row => row.Missed.Count).Min(int.MaxValue);
        return toSeq(read.Filter(row => row.Missed.Count == fewest).Map(Matched).OrderByDescending(static match => match.Score)).Strict();

        Option<MaterialAnswer> Seen(int material, int word)
            => colors.Find(word).Match(
                Some: near => Better(near.Find(material), laid.Answer(material, word).Filter(static answer => answer.Clue is not MaterialClue.Told { Fact: MaterialFact.Layer })),
                None: () => bare.Answer(material, word));

        Seq<int> Missed(MaterialCandidate material, Reading reading)
            => toSeq(Range(0, words.Count)).Filter(word => reading.Words[word].IsNone
                && (colors.ContainsKey(word) ? reach[word] is 0 || material.Appearance.IsSome : laid.Weights[word] > 0d)).Strict();

        MaterialMatch Matched((MaterialCandidate Material, int Index, Reading Read, Seq<int> Missed) row) {
            Option<AppearanceDifference> alike = likeness.Find(row.Index);
            Seq<(MaterialClue Clue, string Word, double Part)> parts = row.Read.Words.Map((held, word) => held.Map(found => (found.Clue, Word: words[word], Part: found.Worth * weights[word])))
                .Somes().Strict();
            return new MaterialMatch(row.Material, total switch {
                > 0d => (parts.Sum(static part => part.Part) + alike.Map(difference => whole * double.Exp(-difference.Distance)).IfNone(0d)) / total,
                _ => 0d,
            }) {
                Design = row.Read.Design,
                Why = alike.Map<MaterialClue>(static difference => new MaterialClue.Alike(difference)).ToSeq() + toSeq(parts.GroupBy(static part => part.Clue)
                    .OrderByDescending(static group => group.Sum(static part => part.Part))
                    .Select(static group => group.Key with { Words = toSeq(group.Select(static part => part.Word)).Strict() })).Strict(),
                Missed = row.Missed.Map(word => words[word]).Strict(),
            };
        }
    }

    private static Option<MaterialAnswer> Better(Option<MaterialAnswer> color, Option<MaterialAnswer> told)
        => color.Filter(held => told.ForAll(other => held.Worth >= other.Worth)) || told;

    // --- [COLORS]

    private static Seq<(int First, int Count, Unicolour Color)> Runs(Seq<string> words)
        => toSeq(LanguageExt.List.unfold(0, first => first < words.Count
            ? Some(toSeq(Range(1, words.Count - first)).Rev().Choose(count => s_named(string.Join(' ', words.Skip(first).Take(count))).Map(color => (First: first, Count: count, Color: color))).Head switch {
                var found => (found, first + found.Map(static run => run.Count).IfNone(1)),
            })
            : None)).Somes().Strict();

    private HashMap<int, MaterialAnswer> Near(Unicolour color, Seq<(int Index, Appearance Look)> seen)
        => toHashMap((Likeness with { Color = 1f, Texture = 0f, Unmatched = float.Max(Likeness.Unmatched, 0.5f) })
            .Rank(Appearance.Of(Palette.Of(color)), seen, static row => row.Look).Filter(row => row.Difference.Color.Distance < ColorReach)
            .Map(row => (row.Item.Index, new MaterialAnswer(new MaterialClue.Colored(color, row.Difference.Color), ColorWorth * double.Exp(-row.Difference.Color.Distance)))));
}

// --- [CATALOG]

[Description("Every material of a library beside those of a caller, gathered once for any number of searches")]
public sealed unsafe class MaterialCatalog : IDisposable {
    private const int Kept = 4;

    private readonly MaterialLibrary _library;
    private readonly NativeResource _search;
    private readonly FrozenDictionary<(string Record, string Preset), int> _listed;
    private readonly Atom<Seq<(string Text, MaterialAnswers Found)>> _asked = Atom(Seq<(string Text, MaterialAnswers Found)>());

    [Description("Those of the caller first, then the listing")]
    public Seq<MaterialCandidate> Materials { get; }

    private MaterialCatalog(MaterialLibrary library, Seq<MaterialCandidate.Own> own, nint search) {
        _library = library;
        _search = new NativeResource(search, address => library.Table->search_destroy((material_search*)address), library.Native);
        Materials = own.Map<MaterialCandidate>(static material => material) + MaterialCandidate.Of(library.Listing);
        _listed = Materials.Map(static (material, index) => (Material: material, Index: index)).Choose(static row => row.Material switch {
            MaterialCandidate.Preset { Record.Name: var record, Look.Name: var preset } => Some((Name: (record, preset), row.Index)),
            MaterialCandidate.Chain { Name: var chain } => Some((Name: (chain, ""), row.Index)),
            MaterialCandidate.Own => None,
        }).ToFrozenDictionary(static row => row.Name, static row => row.Index);
    }

    public void Dispose() => _search.Dispose();

    public static Fin<MaterialCatalog> Of(MaterialLibrary library, Seq<MaterialCandidate.Own> own = default) {
        using PinnedMemory pins = new();
        nint entries = (nint)pins.Of<material_search_entry>(own.Map(material => new material_search_entry {
            name = pins.Text(material.Title),
            terms = (sbyte**)pins.Of<nint>(material.Terms.Map(term => (nint)pins.Text(term)).ToArray()),
            term_count = (nuint)material.Terms.Count,
            text = (sbyte*)material.Design.Map(text => (nint)pins.Text(text)).IfNone(0),
        }).ToArray());
        return library.Created((native, error) => {
            material_search* made = null;
            return (library.Table->search_create(native, (material_search_entry*)entries, (nuint)own.Count, &made, error), (nint)made);
        }, nameof(MaterialCatalog), made => new MaterialCatalog(library, own, made));
    }

    [Description("Ranks them for what a person asks. Looks a caller has measured stand in for those the listing leaves out")]
    public Fin<Seq<MaterialMatch>> Find(
        MaterialSearch search, Func<MaterialCandidate, Option<Appearance>>? measured = null,
        [Description("Those a person can be shown, as bodies alone, all of them where nothing says")] Func<MaterialCandidate, bool>? among = null)
        => search.Rank(measured switch {
            null => Materials,
            var known => Materials.Map(material => material with { Appearance = known(material) || material.Appearance }).Strict(),
        }, Answers, among);

    // --- [WORDS]

    private Fin<MaterialAnswers> Answers(string text)
        => string.IsNullOrWhiteSpace(text) ? MaterialAnswers.Empty
            : _asked.Value.Find(row => string.Equals(row.Text, text, StringComparison.Ordinal)).Map(static row => Fin.Succ(row.Found)).IfNone(() => Asked(text).Map(found => {
                _ = _asked.Swap(rows => (text, found).Cons(rows).Take(Kept).Strict());
                return found;
            }));

    private Fin<MaterialAnswers> Asked(string text) {
        using PinnedMemory pins = new();
        nint typed = (nint)pins.Text(text);
        return _search.Retained(search => _library.Created((_, error) => {
            material_matches* found = null;
            return (_library.Table->search_find((material_search*)search, (sbyte*)typed, (nuint)Encoding.UTF8.GetByteCount(text), 0f, &found, error), (nint)found);
        }, text, Read));
    }

    private MaterialAnswers Read(nint found) {
        try {
            material_search_match_list list = _library.Table->matches_read((material_matches*)found);
            int words = checked((int)list.word_count);
            return new MaterialAnswers(
                toSeq(new ReadOnlySpan<material_word>(list.words, words).ToArray()).Map(static word => word.weight).Strict(),
                toSeq(new ReadOnlySpan<material_search_match>(list.matches, checked((int)list.count)).ToArray())
                    .Choose(match => Place(match).Map(place => (Place: place, Row: Row(match, words))))
                    .Fold(HashMap<int, (Option<string> Design, Seq<Option<MaterialAnswer>> Words)>(), static (rows, match) => rows.TryAdd(match.Place, match.Row)));
        } finally {
            _library.Table->matches_destroy((material_matches*)found);
        }
    }

    private Option<int> Place(material_search_match match)
        => match.entry switch {
            > 0 and var entry => Some((int)entry - 1),
            _ => _listed.TryGetValue((MaterialLibrary.Text(match.record), match.preset is null ? "" : MaterialLibrary.Text(match.preset)), out int place) ? Some(place) : None,
        };

    private static (Option<string> Design, Seq<Option<MaterialAnswer>> Words) Row(material_search_match match, int words) {
        Seq<material_answer> answers = toSeq(new ReadOnlySpan<material_answer>(match.answers, words).ToArray());
        return (answers.Exists(static answer => answer.kind is material_answer_kind.layer) ? Some(MaterialLibrary.Text(match.text)) : None, answers.Map(Answer).Strict());
    }

    private static Option<MaterialAnswer> Answer(material_answer answer)
        => (answer.kind switch {
            material_answer_kind.none => Option<MaterialFact>.None,
            material_answer_kind.name => MaterialFact.Name,
            material_answer_kind.look => MaterialFact.Look,
            material_answer_kind.layer => MaterialFact.Layer,
            material_answer_kind.control => MaterialFact.Control,
            material_answer_kind.source => MaterialFact.Source,
            material_answer_kind.meaning => MaterialFact.Meaning,
        }).Map(fact => new MaterialAnswer(new MaterialClue.Told(fact, MaterialLibrary.Text(answer.text), MaterialLibrary.Text(answer.place)), answer.worth));
}
