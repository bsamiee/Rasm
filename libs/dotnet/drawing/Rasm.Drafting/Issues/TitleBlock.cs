using NodaTime;
using NodaTime.Text;

namespace Rasm.Drafting.Issues;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union TitleValue(string, RevisionIndex, LocalDate) {
    public string Text
        => this switch {
            null => "",
            string text => text,
            RevisionIndex index => index.ToString(),
            LocalDate day => LocalDatePattern.Iso.Format(day),
        };

    public static Fin<TitleValue> FromText(RevisionAlphabet _, string text) => (TitleValue)text;
    public static Fin<TitleValue> FromRevision(RevisionAlphabet alphabet, string text) => RevisionIndex.FromLetters(alphabet, text).Map(static TitleValue (index) => index);
    public static Fin<TitleValue> FromDate(RevisionAlphabet _, string text)
        => LocalDatePattern.Iso.Parse(text) is { Success: true } parsed ? (TitleValue)parsed.Value : new DraftingReason.IssueDate(text);
}

public sealed record TitleBlock {
    private TitleBlock(Seq<TitleField> fields, RevisionAlphabet alphabet, HashMap<TitleField, TitleValue> values)
        => (Fields, Alphabet, Values) = (fields, alphabet, values);

    public Seq<TitleField> Fields { get; }
    public RevisionAlphabet Alphabet { get; }
    public HashMap<TitleField, TitleValue> Values { get; }
    public HashMap<TitleField, string> Texts => Values.Map(static value => value.Text);

    public Option<TitleValue> Find(TitleField field) => Values.Find(field);
    public Option<string> Text(TitleField field) => Values.Find(field).Map(static value => value.Text);

    public Option<RevisionIndex> Revision
        => Values.Find(TitleField.Iso7200.RevisionIndex).Bind(static value => value switch {
            RevisionIndex index => Some(index),
            null or string or LocalDate => None,
        });

    public Option<LocalDate> IssueDate
        => Values.Find(TitleField.Iso7200.DateOfIssue).Bind(static value => value switch {
            LocalDate date => Some(date),
            null or string or RevisionIndex => None,
        });

    public Fin<TitleBlock> With(TitleField field, string text)
        => Fields.Exists(declared => declared.Equals(field))
            ? field.Read(Alphabet, Some(text)).Map(value => new TitleBlock(Fields, Alphabet,
                value.Match(Some: held => Values.AddOrUpdate(field, held), None: () => Values.Remove(field))))
            : new DraftingReason.TitleUnknown([field]);

    public Fin<TitleBlock> NextIssue(LocalDate issueDate) {
        TitleField revision = TitleField.Iso7200.RevisionIndex;
        TitleField date = TitleField.Iso7200.DateOfIssue;
        Seq<TitleField> unknown = Seq(revision, date).Filter(field => !Fields.Exists(declared => declared.Equals(field)));
        return unknown.IsEmpty
            ? Revision.Match(Some: static current => current.Next(), None: () => RevisionIndex.First(Alphabet))
                .Map(next => new TitleBlock(Fields, Alphabet, Values.AddOrUpdate(revision, next).AddOrUpdate(date, issueDate)))
            : new DraftingReason.TitleUnknown(unknown);
    }

    [MethodShape]
    public static Fin<TitleBlock> Validated(Seq<TitleField> fields, RevisionAlphabet alphabet, HashMap<TitleField, string> entries) {
        Seq<TitleField> declared = fields.Strict();
        FrozenSet<TitleField> allowed = declared.ToFrozenSet();
        Seq<string> duplicates = toSeq(declared.GroupBy(static field => field.Name, StringComparer.OrdinalIgnoreCase)
            .Where(static group => group.Skip(1).Any())
            .Select(static group => group.Key)).Strict();
        Seq<TitleField> unknown = toSeq(entries.Keys.Where(field => !allowed.Contains(field))).Strict();
        return (guard<Error>(duplicates.IsEmpty, () => new DraftingReason.Repeated(duplicates)).ToFin(),
                declared.Traverse(field => field.Read(alphabet, entries.Find(field)).Map(value => value.Map(held => (field, held)))).As(),
                guard<Error>(unknown.IsEmpty, () => new DraftingReason.TitleUnknown(unknown)).ToFin())
            .Apply((_, values, _) => new TitleBlock(declared, alphabet, toHashMap(values.Somes()))).As();
    }
}
