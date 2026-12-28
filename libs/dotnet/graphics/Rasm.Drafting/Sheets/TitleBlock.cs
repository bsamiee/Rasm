using NodaTime;
using NodaTime.Text;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union TitleValue(string, RevisionIndex, LocalDate) {
    public string Text
        => this switch {
            null => "",
            string text => text,
            RevisionIndex index => index.ToString(),
            LocalDate day => LocalDatePattern.Iso.Format(day),
        };

    public static Fin<TitleValue> FromText(RevisionScheme _, string text) => (TitleValue)text;
    public static Fin<TitleValue> FromRevision(RevisionScheme scheme, string text) => RevisionIndex.Read(scheme, text).Map(static TitleValue (index) => index);
    public static Fin<TitleValue> FromDate(RevisionScheme _, string text)
        => LocalDatePattern.Iso.Parse(text) is { Success: true } parsed ? (TitleValue)parsed.Value : Fault.Of(DraftingReason.Unreadable, text);
}

public sealed record TitleBlock {
    private TitleBlock(Seq<TitleField> fields, RevisionScheme scheme, HashMap<TitleField, TitleValue> values, Seq<Revision> history = default)
        => (Fields, Scheme, Values, History) = (fields, scheme, values, history);

    public Seq<TitleField> Fields { get; }
    public RevisionScheme Scheme { get; }
    public HashMap<TitleField, TitleValue> Values { get; }
    public Seq<Revision> History { get; }

    [MethodShape]
    public static Fin<TitleBlock> Validated(Seq<TitleField> fields, RevisionScheme scheme, HashMap<TitleField, string> entries) {
        Seq<TitleField> declared = fields.Strict();
        Seq<string> repeated = toSeq(declared.CountBy(static field => field.Name, StringComparer.OrdinalIgnoreCase)
            .Where(static held => held.Value > 1).Select(static held => held.Key)).Strict();
        FrozenSet<TitleField> allowed = declared.ToFrozenSet();
        return (Fault.Unless(repeated.IsEmpty, DraftingReason.Repeated, string.Join(", ", repeated)),
                declared.Traverse(field => field.Read(scheme, entries.Find(field)).Map(value => value.Map(held => (field, held)))).As(),
                toSeq(entries.Keys).Traverse(field => Fault.Unless(allowed.Contains(field), DraftingReason.Undeclared, field.Name)).As())
            .Apply((_, values, _) => new TitleBlock(declared, scheme, toHashMap(values.Somes()))).As();
    }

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
        => Fault.Unless(Fields.Exists(declared => declared.Equals(field)), DraftingReason.Undeclared, field.Name)
            .Bind(_ => field.Read(Scheme, Some(text)))
            .Map(value => new TitleBlock(Fields, Scheme, value.Match(Some: held => Values.AddOrUpdate(field, held), None: () => Values.Remove(field)), History));

    public Fin<TitleBlock> Issue(Revision revision)
        => (Seq<TitleField>(TitleField.Iso7200.RevisionIndex, TitleField.Iso7200.DateOfIssue)
                .Traverse(field => Fault.Unless(Fields.Exists(declared => declared.Equals(field)), DraftingReason.Undeclared, field.Name)).As(),
            Fault.Unless(revision.Index.Scheme == Scheme && Revision.ForAll(held => revision.Index > held), DraftingReason.Order, revision.Index))
            .Apply((_, _) => new TitleBlock(
                Fields, Scheme, Values.AddOrUpdate(TitleField.Iso7200.RevisionIndex, revision.Index).AddOrUpdate(TitleField.Iso7200.DateOfIssue, revision.Date),
                History.Add(revision))).As();

    public Fin<TitleBlock> NextIssue(LocalDate date, string description = "")
        => Revision.Match(Some: static current => current.Next(), None: () => RevisionIndex.Validated(Scheme, 1))
            .Bind(next => Issue(new Revision(next, date, description)));
}
