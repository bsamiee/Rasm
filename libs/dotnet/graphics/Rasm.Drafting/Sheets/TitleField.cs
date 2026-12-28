using System.Diagnostics.CodeAnalysis;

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
