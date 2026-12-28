using System.ComponentModel;
using System.Text;
using Rasm.ClangSharp;
using Rasm.Imaging.Analysis;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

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
        _search = new NativeResource(search, static address => MaterialLibrary.Table->search_destroy((material_search*)address), library.Native);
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
            return (MaterialLibrary.Table->search_create(native, (material_search_entry*)entries, (nuint)own.Count, &made, error), (nint)made);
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
            return (MaterialLibrary.Table->search_find((material_search*)search, (sbyte*)typed, (nuint)Encoding.UTF8.GetByteCount(text), 0f, &found, error), (nint)found);
        }, text, Read));
    }

    private MaterialAnswers Read(nint found) {
        try {
            material_search_match_list list = MaterialLibrary.Table->matches_read((material_matches*)found);
            int words = checked((int)list.word_count);
            return new MaterialAnswers(
                toSeq(new ReadOnlySpan<material_word>(list.words, words).ToArray()).Map(static word => word.weight).Strict(),
                toSeq(new ReadOnlySpan<material_search_match>(list.matches, checked((int)list.count)).ToArray())
                    .Choose(match => Place(match).Map(place => (Place: place, Row: Row(match, words))))
                    .Fold(HashMap<int, (Option<string> Design, Seq<Option<MaterialAnswer>> Words)>(), static (rows, match) => rows.TryAdd(match.Place, match.Row)));
        } finally {
            MaterialLibrary.Table->matches_destroy((material_matches*)found);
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
