using NodaTime;
using NodaTime.Text;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TitleField {
    public static readonly TitleField LegalOwner = Iso("Legal owner", "5.1.2", required: true, None);
    public static readonly TitleField IdentificationNumber = Iso("Identification number", "5.1.3", required: true, 16);
    public static readonly TitleField RevisionIndex = Iso("Revision index", "5.1.4", required: false, 2, AsRevision);
    public static readonly TitleField DateOfIssue = Iso("Date of issue", "5.1.5", required: true, 10, AsDate);
    public static readonly TitleField SegmentNumber = Iso("Segment/sheet number", "5.1.6", required: true, 4);
    public static readonly TitleField SegmentCount = Iso("Number of segments/sheets", "5.1.7", required: false, 4);
    public static readonly TitleField LanguageCode = Iso("Language code", "5.1.8", required: false, 4);
    public static readonly TitleField Title = Iso("Title", "5.2.2", required: true, 25);
    public static readonly TitleField SupplementaryTitle = Iso("Supplementary title", "5.2.3", required: false, 50);
    public static readonly TitleField ResponsibleDepartment = Iso("Responsible department", "5.3.2", required: false, 10);
    public static readonly TitleField TechnicalReference = Iso("Technical reference", "5.3.3", required: false, 20);
    public static readonly TitleField ApprovalPerson = Iso("Approval person", "5.3.4", required: true, 20);
    public static readonly TitleField Creator = Iso("Creator", "5.3.5", required: true, 20);
    public static readonly TitleField DocumentType = Iso("Document type", "5.3.6", required: true, 30);
    public static readonly TitleField Classification = Iso("Classification/key words", "5.3.7", required: false, None);
    public static readonly TitleField DocumentStatus = Iso("Document status", "5.3.8", required: false, 20);
    public static readonly TitleField PageNumber = Iso("Page number", "5.3.9", required: false, 4);
    public static readonly TitleField PageCount = Iso("Number of pages", "5.3.10", required: false, 4);
    public static readonly TitleField PaperSize = Iso("Paper size", "5.3.11", required: false, 4);

    public static Seq<TitleField> Iso7200 { get; } = [
        LegalOwner, IdentificationNumber, RevisionIndex, DateOfIssue, SegmentNumber, SegmentCount, LanguageCode, Title, SupplementaryTitle,
        ResponsibleDepartment, TechnicalReference, ApprovalPerson, Creator, DocumentType, Classification, DocumentStatus, PageNumber, PageCount, PaperSize,
    ];

    public static readonly TitleField ProjectName = new("Project name", required: false);
    public static readonly TitleField Client = new("Client", required: false);
    public static readonly TitleField Checker = new("Checker", required: false);
    public static readonly TitleField Scale = new("Scale", required: false);
    public static readonly TitleField Weight = new("Weight", required: false);
    public static readonly TitleField DesignActivity = new("Design activity identification", required: false);

    private readonly Func<RevisionScheme, string, Fin<string>> _read;

    public string Name { get; }
    public bool Required { get; }
    public Option<int> RecommendedLength { get; }
    public Option<Clause> Source { get; private init; }

    private TitleField(string name, bool required, Option<int> recommendedLength = default, Func<RevisionScheme, string, Fin<string>>? read = null)
        => (Name, Required, RecommendedLength, _read) = (name, required, recommendedLength, read ?? AsText);

    [MethodShape]
    public static Fin<TitleField> Validated(
        string name, bool required = false, Option<int> recommendedLength = default, Func<RevisionScheme, string, Fin<string>>? read = null)
        => name.Trim() switch {
            "" => Fault.Of(DraftingReason.Blank, nameof(Name)),
            var key when Iso7200.Exists(field => string.Equals(field.Name, key, StringComparison.OrdinalIgnoreCase)) => Fault.Of(DraftingReason.Repeated, key),
            var key => new TitleField(key, required, recommendedLength, read),
        };

    public Fin<Option<string>> Read(RevisionScheme scheme, Option<string> value)
        => value.Map(static text => text.Trim()).Filter(static text => text.Length > 0).Match(
            Some: text => _read(scheme, text)
                .Bind<string>(held => string.IsNullOrWhiteSpace(held) ? Fault.Of(DraftingReason.Blank, Name) : held)
                .Map(static held => Some(held))
                .MapFail(error => Fault.Of(DraftingReason.Unreadable, Name, inner: error)),
            None: () => Required ? Fault.Of(DraftingReason.Missing, Name) : Option<string>.None);

    public static Fin<string> AsText(RevisionScheme _, string text) => text;
    public static Fin<string> AsRevision(RevisionScheme scheme, string text) => Sheets.RevisionIndex.Read(scheme, text).Map(static index => index.ToString());

    public static Fin<string> AsDate(RevisionScheme _, string text)
        => LocalDatePattern.Iso.Parse(text) is { Success: true } parsed ? LocalDatePattern.Iso.Format(parsed.Value) : Fault.Of(DraftingReason.Unreadable, text);

    private static TitleField Iso(string name, string subclause, bool required, Option<int> recommendedLength, Func<RevisionScheme, string, Fin<string>>? read = null)
        => new(name, required, recommendedLength, read) { Source = Publication.Iso7200.At(subclause) };
}

public sealed record TitleBlock {
    public Seq<TitleField> Fields { get; }
    public RevisionScheme Scheme { get; }
    public HashMap<TitleField, string> Values { get; private init; }
    public Seq<RevisionEntry> History { get; private init; }

    private TitleBlock(Seq<TitleField> fields, RevisionScheme scheme, HashMap<TitleField, string> values)
        => (Fields, Scheme, Values) = (fields, scheme, values);

    public Option<RevisionIndex> Revision => Text(TitleField.RevisionIndex).Bind(text => RevisionIndex.Read(Scheme, text).ToOption());
    public Option<LocalDate> IssueDate => Text(TitleField.DateOfIssue).Bind(static text => LocalDatePattern.Iso.Parse(text) is { Success: true } parsed ? Some(parsed.Value) : None);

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

    public Option<string> Text(TitleField field) => Values.Find(field);

    public Fin<TitleBlock> With(TitleField field, string text)
        => Declared(field).Bind(_ => field.Read(Scheme, Some(text)))
            .Map(value => this with { Values = value.Match(Some: held => Values.AddOrUpdate(field, held), None: () => Values.Remove(field)) });

    public Fin<TitleBlock> Issue(RevisionEntry revision)
        => (Declared(TitleField.RevisionIndex), Declared(TitleField.DateOfIssue),
            Fault.Unless(revision.Index.Scheme == Scheme && Revision.ForAll(held => revision.Index > held), DraftingReason.Order, revision.Index))
            .Apply((_, _, _) => this with {
                Values = Values.AddOrUpdate(TitleField.RevisionIndex, revision.Index.ToString()).AddOrUpdate(TitleField.DateOfIssue, LocalDatePattern.Iso.Format(revision.Date)),
                History = History.Add(revision),
            }).As();

    private Fin<Unit> Declared(TitleField field) => Fault.Unless(Fields.Exists(declared => declared == field), DraftingReason.Undeclared, field.Name);

    public Fin<TitleBlock> NextIssue(LocalDate date, string description = "")
        => Revision.Match(Some: static current => current.Next(), None: () => RevisionIndex.Validated(Scheme, 1))
            .Bind(next => Issue(new RevisionEntry(next, date, description)));
}

public sealed record TitleBlockForm {
    public static readonly TitleBlockForm Iso7200Compact = Iso("Figure 1",
        (TitleField.DocumentType, 74, 2, 135, 3), (TitleField.DocumentStatus, 135, 2, 180, 3),
        (TitleField.LegalOwner, 0, 0, 32, 2), (TitleField.Creator, 32, 1, 74, 2), (TitleField.ApprovalPerson, 32, 0, 74, 1));

    public static readonly TitleBlockForm Iso7200Extended = Iso("Figure 2",
        (TitleField.Creator, 74, 3, 116, 4), (TitleField.ApprovalPerson, 116, 3, 158, 4), (TitleField.Classification, 158, 3, 180, 4),
        (TitleField.LegalOwner, 0, 0, 74, 3), (TitleField.DocumentType, 74, 2, 129, 3), (TitleField.DocumentStatus, 129, 2, 180, 3));

    public static readonly TitleBlockForm AsmeSmall = Inches(
        "Fig. 5-1", (6.25m, 4.25m, 3.87m, 3.25m, 2.75m, 1.75m, 0.38m), (0.25m, 0.62m, 1.38m, 2m));

    public static readonly TitleBlockForm AsmeLarge = Inches(
        "Fig. 5-2", (7.62m, 5.12m, 4.75m, 3.75m, 3.5m, 1.75m, 0.5m), (0.25m, 0.75m, 1.88m, 2.5m));

    public UnitsNet.Length Width { get; }
    public UnitsNet.Length Height { get; }
    public Seq<(Seq<TitleField> Fields, SheetBounds Area)> Cells { get; }
    public HashMap<TitleField, string> Captions { get; init; }
    public Option<Clause> Source { get; private init; }

    private TitleBlockForm(UnitsNet.Length width, UnitsNet.Length height, Seq<(Seq<TitleField> Fields, SheetBounds Area)> cells) => (Width, Height, Cells) = (width, height, cells);

    [MethodShape]
    public static Fin<TitleBlockForm> Validated(UnitsNet.Length width, UnitsNet.Length height, Seq<(Seq<TitleField> Fields, SheetBounds Area)> cells)
        => (Fault.Unless(SheetBounds.Positive(width) && SheetBounds.Positive(height), DraftingReason.Range, (width, height)),
            cells.Map((cell, index) => Fault.Unless(SheetBounds.Positive(cell.Area.Width) && SheetBounds.Positive(cell.Area.Height)
                && cell.Area.Left >= UnitsNet.Length.Zero && cell.Area.Bottom >= UnitsNet.Length.Zero && cell.Area.Right <= width && cell.Area.Top <= height,
                DraftingReason.Range, cell.Area, index)).Traverse(identity).As())
            .Apply((_, _) => new TitleBlockForm(width, height, cells.Strict())).As();

    public TitleBlockForm Extended(params Seq<TitleField> fields) {
        UnitsNet.Length row = Cells.Filter(cell => cell.Area.Top == Height).Map(static cell => cell.Area.Height).Min(Height);
        UnitsNet.Length width = Width / int.Max(1, fields.Count);
        return fields.IsEmpty ? this : new(Width, Height + row,
            Cells + fields.Map((field, index) => (Fields: Seq(field), Area: new SheetBounds(width * index, Height, width * (index + 1), Height + row)))) { Captions = Captions, Source = Source };
    }

    internal DrawingMarks Marks(TitleBlock block, StyleMetrics style, bool blanks) {
        StrokeStyle thin = style.Lines.Narrow;
        return new(
            ((StrokeStyle)style.Lines.Wide, new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, Width, Height).Outline).Cons(Cells.Map(cell => (thin, cell.Area.Outline))),
            Cells.Bind(cell => {
                Seq<(TitleField Field, Option<string> Caption, Option<string> Text)> rows = cell.Fields
                    .Map(field => (Field: field, Caption: Captions.Find(field), Text: block.Text(field) || (blanks && block.Fields.Exists(field.Equals) ? Some("") : None)))
                    .Filter(static row => row.Caption.IsSome || row.Text.IsSome).Strict();
                UnitsNet.Length pitch = cell.Area.Height / int.Max(1, rows.Count);
                return rows.Map((row, index) => (row.Field, row.Caption, row.Text, Top: cell.Area.Top - pitch * index)).Bind(row =>
                    row.Caption.Map(caption => style.Written(caption, cell.Area, row.Top - pitch / 5, UnitMath.Min(style.Height * 0.7m, pitch / 4))).ToSeq()
                    + row.Text.Map(text => style.Written(text, cell.Area, row.Top - pitch * (row.Caption.IsSome ? 0.65m : 0.5m), UnitMath.Min(style.Height, pitch / 2)) with { Field = row.Field }).ToSeq());
            }));
    }

    private static TitleBlockForm Iso(string figure, params Seq<(TitleField Field, int Left, int Bottom, int Right, int Top)> cells) {
        int rows = cells.Max(static cell => cell.Top);
        UnitsNet.Length pitch = UnitsNet.Length.FromMillimeters(9);
        SheetBounds Cell(int left, int bottom, int right, int top) => new(UnitsNet.Length.FromMillimeters(left), pitch * bottom, UnitsNet.Length.FromMillimeters(right), pitch * top);
        return new(UnitsNet.Length.FromMillimeters(180), pitch * rows, [
            ([TitleField.ResponsibleDepartment], Cell(0, rows - 1, 32, rows)), ([TitleField.TechnicalReference], Cell(32, rows - 1, 74, rows)),
            .. cells.Map(cell => (Seq(cell.Field), Cell(cell.Left, cell.Bottom, cell.Right, cell.Top))),
            ([TitleField.Title, TitleField.SupplementaryTitle], Cell(74, 0, 129, 2)), ([TitleField.IdentificationNumber], Cell(129, 1, 180, 2)),
            ([TitleField.RevisionIndex], Cell(129, 0, 136, 1)), ([TitleField.DateOfIssue], Cell(136, 0, 161, 1)),
            ([TitleField.LanguageCode], Cell(161, 0, 171, 1)), ([TitleField.SegmentNumber], Cell(171, 0, 180, 1)),
        ]) { Source = Publication.Iso7200.At(figure) };
    }

    private static TitleBlockForm Inches(
        string figure, (decimal Width, decimal Title, decimal Activity, decimal Weight, decimal Number, decimal Sheet, decimal Revision) fromRight,
        (decimal Scale, decimal Number, decimal Title, decimal Height) up) {
        SheetBounds Cell(decimal left, decimal right, decimal bottom, decimal top)
            => new(UnitsNet.Length.FromInches(fromRight.Width - left), UnitsNet.Length.FromInches(bottom), UnitsNet.Length.FromInches(fromRight.Width - right), UnitsNet.Length.FromInches(top));
        return new(UnitsNet.Length.FromInches(fromRight.Width), UnitsNet.Length.FromInches(up.Height), [
            ([TitleField.LegalOwner], Cell(fromRight.Title, 0, up.Title, up.Height)),
            ([TitleField.Title, TitleField.SupplementaryTitle], Cell(fromRight.Title, 0, up.Number, up.Title)),
            ([TitleField.PaperSize], Cell(fromRight.Title, fromRight.Activity, up.Scale, up.Number)),
            ([TitleField.DesignActivity], Cell(fromRight.Activity, fromRight.Number, up.Scale, up.Number)),
            ([TitleField.IdentificationNumber], Cell(fromRight.Number, fromRight.Revision, up.Scale, up.Number)),
            ([TitleField.RevisionIndex], Cell(fromRight.Revision, 0, up.Scale, up.Number)),
            ([TitleField.Scale], Cell(fromRight.Title, fromRight.Weight, 0, up.Scale)),
            ([TitleField.Weight], Cell(fromRight.Weight, fromRight.Sheet, 0, up.Scale)),
            ([TitleField.SegmentNumber, TitleField.SegmentCount], Cell(fromRight.Sheet, 0, 0, up.Scale)),
            ([TitleField.Creator, TitleField.Checker, TitleField.ApprovalPerson, TitleField.DateOfIssue], Cell(fromRight.Width, fromRight.Title, 0, up.Height)),
        ]) { Source = Publication.AsmeY14Part1.At(figure) };
    }
}
