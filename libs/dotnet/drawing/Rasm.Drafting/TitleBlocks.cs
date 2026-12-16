using System.Diagnostics.CodeAnalysis;
using NodaTime;
using NodaTime.Text;

namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Obligation {
    Optional,
    Mandatory,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class RevisionAlphabet {
    public static readonly RevisionAlphabet Asme = new(symbols: "ABCDEFGHJKLMNPRTUVWY", maxLetters: 3);
    public static readonly RevisionAlphabet Iso = new(symbols: "ABCDEFGHJKLMNPQRSTUVWXYZ", maxLetters: 3);

    public string Symbols { get; }
    public int MaxLetters { get; }
    public int Count => Range(0, MaxLetters).Fold(0, (count, _) => (count + 1) * Symbols.Length);
}

[ComplexValueObject(SkipToString = true)]
[ValidationError<DraftingReason>]
public sealed partial class RevisionIndex {
    public RevisionAlphabet Alphabet { get; }
    public int Ordinal { get; }

    [MethodShape]
    public static Fin<RevisionIndex> Validated(RevisionAlphabet alphabet, int ordinal)
        => TryCreate(alphabet, ordinal, out RevisionIndex? index, out DraftingReason? fault) ? index : fault;

    static partial void ValidateFactoryArguments(ref DraftingReason? validationError, ref RevisionAlphabet alphabet, ref int ordinal)
        => validationError = ordinal >= 1 && ordinal <= alphabet.Count ? null : new DraftingReason.RevisionOrdinal(alphabet, ordinal);

    public static Fin<RevisionIndex> FromLetters(RevisionAlphabet alphabet, string text)
        => (text.Length >= 1 && text.Length <= alphabet.MaxLetters
                ? toSeq(text).FoldM(0, (ordinal, letter) => alphabet.Symbols.IndexOf(char.ToUpperInvariant(letter), StringComparison.Ordinal) is >= 0 and var digit
                    ? Some(ordinal * alphabet.Symbols.Length + digit + 1)
                    : Option<int>.None).As()
                : None)
            .Match(Some: ordinal => Validated(alphabet, ordinal), None: () => new DraftingReason.RevisionLetters(alphabet, text));

    public Fin<RevisionIndex> Next() => Validated(Alphabet, Ordinal + 1);

    public override string ToString()
        => string.Concat(LanguageExt.List.unfold(Ordinal, rest => rest > 0 && int.DivRem(rest - 1, Alphabet.Symbols.Length) is (var next, var letter)
            ? Some((Alphabet.Symbols[letter], next))
            : None).Reverse());
}

public readonly union TitleValue(string, RevisionIndex, LocalDate) {
    public string Text
        => this switch {
            string text => text,
            RevisionIndex index => index.ToString(),
            LocalDate day => LocalDatePattern.Iso.Format(day),
        };

    public static Fin<TitleValue> FromText(RevisionAlphabet _, string text) => (TitleValue)text;
    public static Fin<TitleValue> FromRevision(RevisionAlphabet alphabet, string text) => RevisionIndex.FromLetters(alphabet, text).Map(static TitleValue (index) => index);
    public static Fin<TitleValue> FromDate(RevisionAlphabet _, string text)
        => LocalDatePattern.Iso.Parse(text) is { Success: true } parsed ? (TitleValue)parsed.Value : new DraftingReason.IssueDate(text);
}

public closed partial class TitleField {
    private TitleField(Obligation obligation, Func<RevisionAlphabet, string, Fin<TitleValue>> read) => (Obligation, Read) = (obligation, read);
    public abstract string Name { get; }
    public Obligation Obligation { get; }
    public Func<RevisionAlphabet, string, Fin<TitleValue>> Read { get; }

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is TitleField other && (Name, Obligation, Read).Equals((other.Name, other.Obligation, other.Read));
    public override int GetHashCode() => (Name, Obligation, Read).GetHashCode();

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Iso7200 : TitleField {
        public static readonly Iso7200 LegalOwner = new("Legal owner", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 IdentificationNumber = new("Identification number", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 RevisionIndex = new("Revision index", Obligation.Optional, TitleValue.FromRevision);
        public static readonly Iso7200 DateOfIssue = new("Date of issue", Obligation.Mandatory, TitleValue.FromDate);
        public static readonly Iso7200 SegmentNumber = new("Segment/sheet number", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 SegmentCount = new("Number of segments/sheets", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 LanguageCode = new("Language code", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 Title = new("Title", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 SupplementaryTitle = new("Supplementary title", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 ResponsibleDepartment = new("Responsible department", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 TechnicalReference = new("Technical reference", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 ApprovalPerson = new("Approval person", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 Creator = new("Creator", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 DocumentType = new("Document type", Obligation.Mandatory, TitleValue.FromText);
        public static readonly Iso7200 Classification = new("Classification/key words", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 DocumentStatus = new("Document status", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 PageNumber = new("Page number", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 PageCount = new("Number of pages", Obligation.Optional, TitleValue.FromText);
        public static readonly Iso7200 PaperSize = new("Paper size", Obligation.Optional, TitleValue.FromText);

        public override string Name => Key;
    }

    public sealed class Custom : TitleField {
        private Custom(string name, Obligation obligation, Func<RevisionAlphabet, string, Fin<TitleValue>> read) : base(obligation, read) => Name = name;
        public override string Name { get; }

        public static readonly Custom ProjectName = new("Project name", Obligation.Optional, TitleValue.FromText);
        public static readonly Custom Client = new("Client", Obligation.Optional, TitleValue.FromText);
        public static readonly Custom Checker = new("Checker", Obligation.Optional, TitleValue.FromText);

        [MethodShape]
        public static Fin<Custom> Validated(string name, Obligation obligation, Func<RevisionAlphabet, string, Fin<TitleValue>> read) {
            string trimmed = name.Trim();
            return (guard<Error>(trimmed.Length > 0, () => new DraftingReason.Blank(name)).ToFin(),
                    guard<Error>(!Iso7200.TryGet(trimmed, out _), () => new DraftingReason.Repeated([trimmed])).ToFin(),
                    guard<Error>(Enum.IsDefined(obligation),
                        () => new DraftingReason.Unknown($"Invalid obligation {obligation}")).ToFin())
                .Apply((_, _, _) => new Custom(trimmed, obligation, read)).As();
        }
    }
}

public sealed record TitleBlock {
    private TitleBlock(HashMap<TitleField, TitleValue> values) => Values = values;
    public HashMap<TitleField, TitleValue> Values { get; }

    [MethodShape]
    public static Fin<TitleBlock> Validated(Seq<TitleField> fields, RevisionAlphabet alphabet, HashMap<TitleField, string> entries) {
        ILookup<string, TitleField> declared = fields.ToLookup(static field => field.Name, StringComparer.OrdinalIgnoreCase);
        Seq<TitleField> unknown = toSeq(entries.Keys.Where(field => !declared[field.Name].Contains(field))).Strict();
        return (guard<Error>(declared.Count == fields.Count, () => new DraftingReason.Repeated(fields.Map(static field => field.Name))).ToFin(),
                fields.Traverse(field => entries.Find(field).Map(static text => text.Trim()).Filter(static text => text.Length > 0).Match(
                    Some: text => field.Read(alphabet, text).Map(value => Some((Field: field, Value: value))).MapFail(error => new DraftingReason.TitleInvalid(field, error)),
                    None: () => guard<Error>(field.Obligation is Obligation.Optional, () => new DraftingReason.TitleMissing(field)).ToFin()
                        .Map(static _ => Option<(TitleField Field, TitleValue Value)>.None))).As(),
                guard<Error>(unknown.IsEmpty, () => new DraftingReason.TitleUnknown(unknown)).ToFin())
            .Apply(static (_, values, _) => new TitleBlock(toHashMap(values.Somes()))).As();
    }
}
