using System.Diagnostics.CodeAnalysis;

namespace Rasm.Drafting.Issues;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial class TitleField {
    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Iso7200 : TitleField {
        public static readonly Iso7200 LegalOwner = new("Legal owner", required: true);
        public static readonly Iso7200 IdentificationNumber = new("Identification number", required: true);
        public static readonly Iso7200 RevisionIndex = new("Revision index", required: false, TitleValue.FromRevision);
        public static readonly Iso7200 DateOfIssue = new("Date of issue", required: true, TitleValue.FromDate);
        public static readonly Iso7200 SegmentNumber = new("Segment/sheet number", required: true);
        public static readonly Iso7200 SegmentCount = new("Number of segments/sheets", required: false);
        public static readonly Iso7200 LanguageCode = new("Language code", required: false);
        public static readonly Iso7200 Title = new("Title", required: true);
        public static readonly Iso7200 SupplementaryTitle = new("Supplementary title", required: false);
        public static readonly Iso7200 ResponsibleDepartment = new("Responsible department", required: false);
        public static readonly Iso7200 TechnicalReference = new("Technical reference", required: false);
        public static readonly Iso7200 ApprovalPerson = new("Approval person", required: true);
        public static readonly Iso7200 Creator = new("Creator", required: true);
        public static readonly Iso7200 DocumentType = new("Document type", required: true);
        public static readonly Iso7200 Classification = new("Classification/key words", required: false);
        public static readonly Iso7200 DocumentStatus = new("Document status", required: false);
        public static readonly Iso7200 PageNumber = new("Page number", required: false);
        public static readonly Iso7200 PageCount = new("Number of pages", required: false);
        public static readonly Iso7200 PaperSize = new("Paper size", required: false);

        public static Seq<TitleField> All => toSeq<TitleField>(Items).Strict();
        public static Seq<TitleField> Mandatory => All.Filter(static item => item.Required).Strict();
        public static Seq<TitleField> Optional => All.Filter(static item => !item.Required).Strict();

        public override string Name => Key;
    }

    public sealed class Custom : TitleField {
        private Custom(string name, bool required = false, Func<RevisionAlphabet, string, Fin<TitleValue>>? read = null)
            : base(required, read ?? TitleValue.FromText) => Name = name;

        public override string Name { get; }

        public static readonly Custom ProjectName = new("Project name");
        public static readonly Custom Client = new("Client");
        public static readonly Custom Checker = new("Checker");

        [MethodShape]
        public static Fin<Custom> Validated(string name, bool required = false, Func<RevisionAlphabet, string, Fin<TitleValue>>? read = null)
            => name.Trim() switch {
                "" => new DraftingReason.Blank(name),
                var key when Iso7200.TryGet(key, out _) => new DraftingReason.Repeated([key]),
                var key => new Custom(key, required, read),
            };
    }

    private readonly Func<RevisionAlphabet, string, Fin<TitleValue>> _read;

    private TitleField(bool required) : this(required, TitleValue.FromText) { }
    private TitleField(bool required, Func<RevisionAlphabet, string, Fin<TitleValue>> read) => (Required, _read) = (required, read);

    public abstract string Name { get; }
    public bool Required { get; }

    public override bool Equals([NotNullWhen(true)] object? obj)
        => obj is TitleField other && (Name, Required, _read).Equals((other.Name, other.Required, other._read));

    public override int GetHashCode() => (Name, Required, _read).GetHashCode();

    public Fin<Option<TitleValue>> Read(RevisionAlphabet alphabet, Option<string> value)
        => value.Map(static text => text.Trim()).Filter(static text => text.Length > 0).Match(
            Some: text => _read(alphabet, text)
                .Bind<TitleValue>(held => string.IsNullOrWhiteSpace(held.Text) ? new DraftingReason.Blank(Name) : held)
                .Map(static held => Some(held))
                .MapFail(error => new DraftingReason.TitleInvalid(this, error)),
            None: () => Required ? new DraftingReason.TitleMissing(this) : Option<TitleValue>.None);
}
