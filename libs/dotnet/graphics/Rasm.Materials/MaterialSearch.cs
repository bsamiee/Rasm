using System.Text;
using System.Text.RegularExpressions;
using Rasm.ClangSharp;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MaterialClue {
    public sealed record Told(
        MaterialAnswerKind Kind, string Text,
        string Place) : MaterialClue;

    public sealed record Alike(AppearanceDifference Difference) : MaterialClue;

    public Seq<string> Words { get; init; }
}

public sealed record MaterialMatch(
    ListedMaterial Material,
    double Score) {
    public Seq<MaterialClue> Why { get; init; }

    public Seq<string> Missed { get; init; }
}

internal sealed record MaterialAnswer(MaterialClue Clue, double Worth);

internal sealed record MaterialReading(Option<string> Design, Seq<Option<MaterialAnswer>> Words) {
    internal Option<MaterialAnswer> this[int word] => Words.At(word).Bind(identity);
}

internal sealed record MaterialAnswers(Seq<double> Weights, HashMap<int, MaterialReading> Found) {
    internal MaterialReading this[int material] => Found.Find(material).IfNone(static () => new MaterialReading(None, []));
}

// --- [SEARCH]

public sealed partial record MaterialSearch {
    private const string Taken = "-";

    private static readonly Func<string, Option<Unicolour>> s_english = memoUnsafe(static (string name) =>
        Optional(Xkcd.FromName(name)) || Optional(Css.FromName(name)) || Optional(IsccNbs.FromName(name)));

    public string Words { get; init; } = "";

    public Option<PictureAppearance> Look { get; init; }

    public AppearanceSearch Likeness { get; init; } = AppearanceSearch.Default;

    public Func<string, Option<Unicolour>> ColorNames { get; init; } = static _ => None;

    public double ColorWorth { get; init; } = 0.75d;

    public float ColorReach { get; init; } = 1.5f;

    [GeneratedRegex(@"[^\s,;،؛、，；]+", RegexOptions.CultureInvariant)]
    private static partial Regex Word { get; }

    internal Fin<Seq<MaterialMatch>> Rank(Seq<ListedMaterial> materials, Func<string, Fin<MaterialAnswers>> answered, Func<ListedMaterial, bool>? among = null) {
        Seq<string> words = toSeq(Word.Matches(Words)).Map(static word => word.Value).Strict();
        Seq<(int Index, ListedMaterial Material)> offered = materials.Map(static (material, index) => (Index: index, Material: material))
            .Filter(row => among is null || among(row.Material)).Strict();
        Seq<(int Index, PictureAppearance Look)> seen = offered.Choose(static row => row.Material.Appearance.Map(look => (row.Index, Look: look))).Strict();
        HashMap<int, HashMap<int, MaterialAnswer>> colors = toHashMap(Colors(words).Bind(run => {
            HashMap<int, MaterialAnswer> near = Near(run.Color, seen);
            return toSeq(Range(run.First, run.Count)).Map(word => (word, near));
        }));
        return from laid in answered(string.Join(' ', words))
               from bare in colors.IsEmpty ? laid : answered(string.Join(' ', words.Map((word, at) => colors.ContainsKey(at) ? Taken : word)))
               select Joined(offered, words, colors, laid, bare,
                   Look.Map(look => toHashMap(Likeness.Rank(look, seen, static row => row.Look).Map(static row => (row.Item.Index, row.Difference)))).IfNone([]));
    }

    private Seq<MaterialMatch> Joined(
        Seq<(int Index, ListedMaterial Material)> offered, Seq<string> words, HashMap<int, HashMap<int, MaterialAnswer>> colors, MaterialAnswers laid, MaterialAnswers bare,
        HashMap<int, AppearanceDifference> likeness) {
        double whole = double.Log(1d + offered.Count);
        Seq<(ListedMaterial Material, int Index, MaterialReading Bare, MaterialReading Laid)> rows = offered.Map(row => (
            row.Material, row.Index, Bare: bare[row.Index] with { Words = words.Map((_, word) => Seen(row.Index, word)).Strict() }, Laid: laid[row.Index])).Strict();
        Seq<double> weights = words.Map((_, word) => (rows.Exists(row => row.Bare[word].IsSome || row.Laid[word].IsSome), colors.ContainsKey(word)) switch {
            (false, _) => 0d,
            (_, true) => whole,
            _ => laid.Weights[word],
        }).Strict();
        double total = weights.Sum(identity) + (Look.IsSome ? whole : 0d);
        Seq<(ListedMaterial Material, int Index, MaterialReading Read, Seq<int> Missed)> read = rows
            .Map(row => (Bare: Missed(row.Material, row.Bare), Laid: Missed(row.Material, row.Laid)) switch {
                var missed when missed.Bare.Count <= missed.Laid.Count => (row.Material, row.Index, Read: row.Bare, Missed: missed.Bare),
                var missed => (row.Material, row.Index, Read: row.Laid, Missed: missed.Laid),
            })
            .Filter(row => words.IsEmpty || row.Read.Words.Exists(static held => held.IsSome)).Strict();
        int fewest = read.Map(static row => row.Missed.Count).Min(int.MaxValue);
        return toSeq(read.Filter(row => row.Missed.Count == fewest).Map(Matched).OrderByDescending(static match => match.Score)).Strict();

        Option<MaterialAnswer> Seen(int material, int word)
            => colors.Find(word).Match(
                Some: near => Better(near.Find(material), laid[material][word].Filter(static answer => answer.Clue is not MaterialClue.Told { Kind: MaterialAnswerKind.Layer })),
                None: () => bare[material][word]);

        Seq<int> Missed(ListedMaterial material, MaterialReading reading)
            => toSeq(Range(0, words.Count)).Filter(word => reading[word].IsNone
                && (colors.ContainsKey(word) ? weights[word] is 0d || material.Appearance.IsSome : laid.Weights[word] > 0d)).Strict();

        MaterialMatch Matched((ListedMaterial Material, int Index, MaterialReading Read, Seq<int> Missed) row) {
            Option<AppearanceDifference> alike = likeness.Find(row.Index);
            Seq<(MaterialClue Clue, string Word, double Part)> parts = words.Map((word, at) => row.Read[at].Map(found => (found.Clue, Word: word, Part: found.Worth * weights[at]))).Somes().Strict();
            return new MaterialMatch(row.Material with { Design = row.Read.Design || row.Material.Design }, total switch {
                > 0d => (parts.Sum(static part => part.Part) + alike.Map(difference => whole * double.Exp(-difference.Distance)).IfNone(0d)) / total,
                _ => 0d,
            }) {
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

    private Seq<(int First, int Count, Unicolour Color)> Colors(Seq<string> words)
        => toSeq(LanguageExt.List.unfold(0, first => first < words.Count
            ? Some(toSeq(Range(1, words.Count - first)).Rev().Map(count => (Count: count, Name: string.Join(' ', words.Skip(first).Take(count))))
                .Choose(run => (ColorNames(run.Name) || s_english(run.Name)).Map(color => (First: first, run.Count, Color: color))).Head switch {
                    var found => (found, first + found.Map(static run => run.Count).IfNone(1)),
                })
            : None)).Somes().Strict();

    private HashMap<int, MaterialAnswer> Near(Unicolour color, Seq<(int Index, PictureAppearance Look)> seen)
        => toHashMap((Likeness with { Color = 1f, Texture = 0f, Unmatched = float.Max(Likeness.Unmatched, 0.5f) })
            .Rank(PictureAppearance.Of(Palette.Of(color)), seen, static row => row.Look).Filter(row => row.Difference.Distance < ColorReach)
            .Map(row => (row.Item.Index, new MaterialAnswer(new MaterialClue.Alike(row.Difference), ColorWorth * double.Exp(-row.Difference.Distance)))));
}

// --- [CATALOG]

public sealed unsafe class MaterialCatalog : IDisposable {
    private const int Kept = 4;

    private readonly MaterialLibrary _library;
    private readonly NativeResource _search;
    private readonly FrozenDictionary<string, int> _listed;
    private readonly Atom<Seq<(string Text, MaterialAnswers Found)>> _asked = Atom(Seq<(string Text, MaterialAnswers Found)>());

    public Seq<ListedMaterial> Materials { get; }

    private MaterialCatalog(MaterialLibrary library, Seq<ListedMaterial> own, nint search) {
        _library = library;
        _search = new NativeResource(search, address => library.Table->search_destroy((material_search*)address), library.Native);
        Materials = (own + library.Listing.Materials).Strict();
        _listed = Materials.Map(static (material, index) => (material.Name, Index: index)).Skip(own.Count).ToFrozenDictionary(static row => row.Name, static row => row.Index, StringComparer.Ordinal);
    }

    public void Dispose() => _search.Dispose();

    public static Fin<MaterialCatalog> Of(MaterialLibrary library, Seq<ListedMaterial> own = default) {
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

    public Fin<Seq<MaterialMatch>> Find(
        MaterialSearch search, Func<ListedMaterial, Option<PictureAppearance>>? measured = null,
        Func<ListedMaterial, bool>? among = null)
        => search.Rank(measured switch {
            null => Materials,
            var known => Materials.Map(material => material with { Appearance = known(material) || material.Appearance }).Strict(),
        }, Answers, among);

    // --- [WORDS]

    private Fin<MaterialAnswers> Answers(string text)
        => text.Length is 0 ? new MaterialAnswers([], [])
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
                toSeq(new ReadOnlySpan<material_search_match>(list.matches, checked((int)list.count)).ToArray()).Choose(match => (match.entry switch {
                    > 0 and var entry => Some((int)entry - 1),
                    _ => _listed.TryGetValue(MaterialLibrary.Text(match.record) + (match.preset is null ? "" : $"/{MaterialLibrary.Text(match.preset)}"), out int listed) ? Some(listed) : None,
                }).Map(place => (Place: place, Read: Read(match, words))))
                    .Fold(HashMap<int, MaterialReading>(), static (rows, row) => rows.TryAdd(row.Place, row.Read)));
        } finally {
            _library.Table->matches_destroy((material_matches*)found);
        }
    }

    private static MaterialReading Read(material_search_match match, int words) {
        Seq<material_answer> answers = toSeq(new ReadOnlySpan<material_answer>(match.answers, words).ToArray());
        return new(answers.Exists(static answer => answer.kind is MaterialAnswerKind.Layer) ? Some(MaterialLibrary.Text(match.text)) : None, answers.Map(Answer).Strict());
    }

    private static Option<MaterialAnswer> Answer(material_answer answer)
        => answer.kind is MaterialAnswerKind.None ? None
            : Some(new MaterialAnswer(new MaterialClue.Told(answer.kind, MaterialLibrary.Text(answer.text), MaterialLibrary.Text(answer.place)), answer.worth));
}
