using System.Diagnostics.CodeAnalysis;
using NodaTime;
using NodaTime.Text;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial class TitleField {
    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Iso7200 : TitleField {
        public static readonly Iso7200 LegalOwner = new("Legal owner", None, "5.1.2", required: true);
        public static readonly Iso7200 IdentificationNumber = new("Identification number", 16, "5.1.3", required: true);
        public static readonly Iso7200 RevisionIndex = new("Revision index", 2, "5.1.4", required: false, TitleValue.FromRevision);
        public static readonly Iso7200 DateOfIssue = new("Date of issue", 10, "5.1.5", required: true, TitleValue.FromDate);
        public static readonly Iso7200 SegmentNumber = new("Segment/sheet number", 4, "5.1.6", required: true);
        public static readonly Iso7200 SegmentCount = new("Number of segments/sheets", 4, "5.1.7", required: false);
        public static readonly Iso7200 LanguageCode = new("Language code", 4, "5.1.8", required: false);
        public static readonly Iso7200 Title = new("Title", 25, "5.2.2", required: true);
        public static readonly Iso7200 SupplementaryTitle = new("Supplementary title", 50, "5.2.3", required: false);
        public static readonly Iso7200 ResponsibleDepartment = new("Responsible department", 10, "5.3.2", required: false);
        public static readonly Iso7200 TechnicalReference = new("Technical reference", 20, "5.3.3", required: false);
        public static readonly Iso7200 ApprovalPerson = new("Approval person", 20, "5.3.4", required: true);
        public static readonly Iso7200 Creator = new("Creator", 20, "5.3.5", required: true);
        public static readonly Iso7200 DocumentType = new("Document type", 30, "5.3.6", required: true);
        public static readonly Iso7200 Classification = new("Classification/key words", None, "5.3.7", required: false);
        public static readonly Iso7200 DocumentStatus = new("Document status", 20, "5.3.8", required: false);
        public static readonly Iso7200 PageNumber = new("Page number", 4, "5.3.9", required: false);
        public static readonly Iso7200 PageCount = new("Number of pages", 4, "5.3.10", required: false);
        public static readonly Iso7200 PaperSize = new("Paper size", 4, "5.3.11", required: false);

        public static Seq<TitleField> All => toSeq<TitleField>(Items).Strict();
        public static Seq<TitleField> Mandatory => All.Filter(static item => item.Required).Strict();
        public static Seq<TitleField> Optional => All.Filter(static item => !item.Required).Strict();

        public Option<int> RecommendedLength { get; }
        internal string Subclause { get; }

        public override string Name => Key;
        public override Option<Clause> Source => Publication.Iso7200.At(Subclause);
    }

    public sealed class Custom : TitleField {
        private Custom(string name, bool required = false, Func<RevisionScheme, string, Fin<TitleValue>>? read = null)
            : base(required, read ?? TitleValue.FromText) => Name = name;

        public override string Name { get; }
        public override Option<Clause> Source => None;

        public static readonly Custom ProjectName = new("Project name");
        public static readonly Custom Client = new("Client");
        public static readonly Custom Checker = new("Checker");
        public static readonly Custom Scale = new("Scale");
        public static readonly Custom Weight = new("Weight");
        public static readonly Custom DesignActivity = new("Design activity identification");

        [MethodShape]
        public static Fin<Custom> Validated(string name, bool required = false, Func<RevisionScheme, string, Fin<TitleValue>>? read = null)
            => name.Trim() switch {
                "" => Fault.Of(DraftingReason.Blank, nameof(Name)),
                var key when Iso7200.TryGet(key, out _) => Fault.Of(DraftingReason.Repeated, key),
                var key => new Custom(key, required, read),
            };
    }

    private readonly Func<RevisionScheme, string, Fin<TitleValue>> _read;

    private TitleField(bool required) : this(required, TitleValue.FromText) { }
    private TitleField(bool required, Func<RevisionScheme, string, Fin<TitleValue>> read) => (Required, _read) = (required, read);

    public abstract string Name { get; }
    public abstract Option<Clause> Source { get; }
    public bool Required { get; }

    public override bool Equals([NotNullWhen(true)] object? obj)
        => obj is TitleField other && (Name, Required, _read).Equals((other.Name, other.Required, other._read));

    public override int GetHashCode() => (Name, Required, _read).GetHashCode();

    public Fin<Option<TitleValue>> Read(RevisionScheme scheme, Option<string> value)
        => value.Map(static text => text.Trim()).Filter(static text => text.Length > 0).Match(
            Some: text => _read(scheme, text)
                .Bind<TitleValue>(held => string.IsNullOrWhiteSpace(held.Text) ? Fault.Of(DraftingReason.Blank, Name) : held)
                .Map(static held => Some(held))
                .MapFail(error => Fault.Of(DraftingReason.Unreadable, Name, inner: error)),
            None: () => Required ? Fault.Of(DraftingReason.Missing, Name) : Option<TitleValue>.None);
}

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

public sealed record TitleBlockForm {
    private TitleBlockForm(UnitsNet.Length width, UnitsNet.Length height, Seq<(Seq<TitleField> Fields, SheetBounds Area)> cells) => (Width, Height, Cells) = (width, height, cells);

    public UnitsNet.Length Width { get; }
    public UnitsNet.Length Height { get; }
    public Seq<(Seq<TitleField> Fields, SheetBounds Area)> Cells { get; }
    public Option<Clause> Source { get; private init; }

    // --- [ISO_7200]

    public static readonly TitleBlockForm Iso7200Compact = Millimeters(27, "Figure 1",
        ([TitleField.Iso7200.ResponsibleDepartment], (0, 18, 32, 27)), ([TitleField.Iso7200.TechnicalReference], (32, 18, 74, 27)),
        ([TitleField.Iso7200.DocumentType], (74, 18, 135, 27)), ([TitleField.Iso7200.DocumentStatus], (135, 18, 180, 27)),
        ([TitleField.Iso7200.LegalOwner], (0, 0, 32, 18)), ([TitleField.Iso7200.Creator], (32, 9, 74, 18)), ([TitleField.Iso7200.ApprovalPerson], (32, 0, 74, 9)),
        ([TitleField.Iso7200.Title, TitleField.Iso7200.SupplementaryTitle], (74, 0, 129, 18)), ([TitleField.Iso7200.IdentificationNumber], (129, 9, 180, 18)),
        ([TitleField.Iso7200.RevisionIndex], (129, 0, 136, 9)), ([TitleField.Iso7200.DateOfIssue], (136, 0, 161, 9)),
        ([TitleField.Iso7200.LanguageCode], (161, 0, 171, 9)), ([TitleField.Iso7200.SegmentNumber], (171, 0, 180, 9)));
    public static readonly TitleBlockForm Iso7200Extended = Millimeters(36, "Figure 2",
        ([TitleField.Iso7200.ResponsibleDepartment], (0, 27, 32, 36)), ([TitleField.Iso7200.TechnicalReference], (32, 27, 74, 36)),
        ([TitleField.Iso7200.Creator], (74, 27, 116, 36)), ([TitleField.Iso7200.ApprovalPerson], (116, 27, 158, 36)), ([TitleField.Iso7200.Classification], (158, 27, 180, 36)),
        ([TitleField.Iso7200.LegalOwner], (0, 0, 74, 27)), ([TitleField.Iso7200.DocumentType], (74, 18, 129, 27)), ([TitleField.Iso7200.DocumentStatus], (129, 18, 180, 27)),
        ([TitleField.Iso7200.Title, TitleField.Iso7200.SupplementaryTitle], (74, 0, 129, 18)), ([TitleField.Iso7200.IdentificationNumber], (129, 9, 180, 18)),
        ([TitleField.Iso7200.RevisionIndex], (129, 0, 136, 9)), ([TitleField.Iso7200.DateOfIssue], (136, 0, 161, 9)),
        ([TitleField.Iso7200.LanguageCode], (161, 0, 171, 9)), ([TitleField.Iso7200.SegmentNumber], (171, 0, 180, 9)));

    private static TitleBlockForm Millimeters(int height, string figure, params Seq<(Seq<TitleField> Fields, (int Left, int Bottom, int Right, int Top) Area)> cells)
        => new(UnitsNet.Length.FromMillimeters(180), UnitsNet.Length.FromMillimeters(height), cells.Map(static cell => (cell.Fields, new SheetBounds(
            UnitsNet.Length.FromMillimeters(cell.Area.Left), UnitsNet.Length.FromMillimeters(cell.Area.Bottom),
            UnitsNet.Length.FromMillimeters(cell.Area.Right), UnitsNet.Length.FromMillimeters(cell.Area.Top)))).Strict()) { Source = Publication.Iso7200.At(figure) };

    // --- [ASME_Y14]

    public static readonly TitleBlockForm AsmeSmall = Inches(
        "Fig. 5-1", (6.25m, 4.25m, 3.87m, 3.25m, 2.75m, 1.75m, 0.38m), (0.25m, 0.62m, 1.38m, 2m));
    public static readonly TitleBlockForm AsmeLarge = Inches(
        "Fig. 5-2", (7.62m, 5.12m, 4.75m, 3.75m, 3.5m, 1.75m, 0.5m), (0.25m, 0.75m, 1.88m, 2.5m));

    private static TitleBlockForm Inches(
        string figure, (decimal Width, decimal Title, decimal Activity, decimal Weight, decimal Number, decimal Sheet, decimal Revision) fromRight,
        (decimal Scale, decimal Number, decimal Title, decimal Height) up) {
        SheetBounds Cell(decimal left, decimal right, decimal bottom, decimal top)
            => new(UnitsNet.Length.FromInches(fromRight.Width - left), UnitsNet.Length.FromInches(bottom), UnitsNet.Length.FromInches(fromRight.Width - right), UnitsNet.Length.FromInches(top));
        return new(UnitsNet.Length.FromInches(fromRight.Width), UnitsNet.Length.FromInches(up.Height), [
            ([TitleField.Iso7200.LegalOwner], Cell(fromRight.Title, 0, up.Title, up.Height)),
            ([TitleField.Iso7200.Title, TitleField.Iso7200.SupplementaryTitle], Cell(fromRight.Title, 0, up.Number, up.Title)),
            ([TitleField.Iso7200.PaperSize], Cell(fromRight.Title, fromRight.Activity, up.Scale, up.Number)),
            ([TitleField.Custom.DesignActivity], Cell(fromRight.Activity, fromRight.Number, up.Scale, up.Number)),
            ([TitleField.Iso7200.IdentificationNumber], Cell(fromRight.Number, fromRight.Revision, up.Scale, up.Number)),
            ([TitleField.Iso7200.RevisionIndex], Cell(fromRight.Revision, 0, up.Scale, up.Number)),
            ([TitleField.Custom.Scale], Cell(fromRight.Title, fromRight.Weight, 0, up.Scale)),
            ([TitleField.Custom.Weight], Cell(fromRight.Weight, fromRight.Sheet, 0, up.Scale)),
            ([TitleField.Iso7200.SegmentNumber, TitleField.Iso7200.SegmentCount], Cell(fromRight.Sheet, 0, 0, up.Scale)),
            ([TitleField.Iso7200.Creator, TitleField.Custom.Checker, TitleField.Iso7200.ApprovalPerson, TitleField.Iso7200.DateOfIssue], Cell(fromRight.Width, fromRight.Title, 0, up.Height)),
        ]) { Source = Publication.AsmeY14Part1.At(figure) };
    }

    [MethodShape]
    public static Fin<TitleBlockForm> Validated(UnitsNet.Length width, UnitsNet.Length height, Seq<(Seq<TitleField> Fields, SheetBounds Area)> cells)
        => (Fault.Unless(SheetBounds.Positive(width) && SheetBounds.Positive(height), DraftingReason.Range, (width, height)),
            cells.Map((cell, index) => Fault.Unless(SheetBounds.Positive(cell.Area.Width) && SheetBounds.Positive(cell.Area.Height)
                && cell.Area.Left >= UnitsNet.Length.Zero && cell.Area.Bottom >= UnitsNet.Length.Zero && cell.Area.Right <= width && cell.Area.Top <= height,
                DraftingReason.Range, cell.Area, index)).Traverse(static held => held).As())
            .Apply((_, _) => new TitleBlockForm(width, height, cells.Strict())).As();

    // --- [MARKS]

    internal SheetMarks Marks(TitleBlock block, StyleMetrics style) {
        LineWidth thin = style.Lines.Narrow;
        return new(
            (style.Lines.Wide, new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, Width, Height).Outline).Cons(Cells.Map(cell => (thin, cell.Area.Outline))),
            Cells.Bind(cell => {
                Seq<string> texts = cell.Fields.Choose(field => block.Text(field)).Strict();
                UnitsNet.Length height = UnitMath.Min(style.Height, cell.Area.Height / (texts.Count + 1));
                UnitsNet.Length pitch = cell.Area.Height / int.Max(1, texts.Count);
                return texts.Map((text, index) => (text, (cell.Area.Left + style.LineThickness * 4, cell.Area.Top - pitch * (index + 0.5m)), height, LabelAnchor.Left));
            }));
    }
}
