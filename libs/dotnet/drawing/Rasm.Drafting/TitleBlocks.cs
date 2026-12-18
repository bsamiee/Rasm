using System.Collections.Generic;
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
    public int Count => Capacity(Symbols.Length, MaxLetters, 0);

    private static int Capacity(int radix, int remaining, int total)
        => remaining <= 0 ? total : Capacity(radix, remaining - 1, (total + 1) * radix);
}

[ComplexValueObject(SkipToString = true)]
[ValidationError<DraftingReason>]
public sealed partial class RevisionIndex : IComparable<RevisionIndex> {
    public RevisionAlphabet Alphabet { get; }
    public int Ordinal { get; }

    public static RevisionIndex First(RevisionAlphabet alphabet) => Create(alphabet, 1);

    [MethodShape]
    public static Fin<RevisionIndex> Validated(RevisionAlphabet alphabet, int ordinal) => TryCreate(alphabet, ordinal, out RevisionIndex? index, out DraftingReason? fault) ? index : fault;

    static partial void ValidateFactoryArguments(ref DraftingReason? validationError, ref RevisionAlphabet alphabet, ref int ordinal)
        => validationError = ordinal >= 1 && ordinal <= alphabet.Count ? null : new DraftingReason.RevisionOrdinal(alphabet, ordinal);

    public static Fin<RevisionIndex> FromLetters(RevisionAlphabet alphabet, string text)
        => text.Length >= 1 && text.Length <= alphabet.MaxLetters
            && ParseOrdinal(alphabet.Symbols.AsSpan(), text.AsSpan(), 0, 0) is > 0 and var ordinal
                ? Create(alphabet, ordinal)
                : new DraftingReason.RevisionLetters(alphabet, text);

    private static int ParseOrdinal(ReadOnlySpan<char> symbols, ReadOnlySpan<char> text, int index, int ordinal)
        => index == text.Length ? ordinal
        : symbols.IndexOf(char.ToUpperInvariant(text[index])) is >= 0 and var digit
            ? ParseOrdinal(symbols, text, index + 1, ordinal * symbols.Length + digit + 1)
            : 0;

    public Fin<RevisionIndex> Next() => Advance(1);
    public Fin<RevisionIndex> Previous() => Advance(-1);

    public Fin<RevisionIndex> Advance(int steps)
        => (long)Ordinal + steps is >= 1 and var next && next <= Alphabet.Count
            ? Create(Alphabet, (int)next)
            : new DraftingReason.RevisionOrdinal(Alphabet, (int)long.Clamp((long)Ordinal + steps, int.MinValue, int.MaxValue));

    public int CompareTo(RevisionIndex? other)
        => other is null ? 1
        : ReferenceEquals(Alphabet, other.Alphabet) ? Ordinal.CompareTo(other.Ordinal)
        : string.CompareOrdinal(Alphabet.Symbols, other.Alphabet.Symbols) is var alphabet and not 0 ? alphabet
        : Ordinal.CompareTo(other.Ordinal);

    public static bool operator <(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) < 0;
    public static bool operator <=(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) <= 0;
    public static bool operator >(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) > 0;
    public static bool operator >=(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) >= 0;

    public override string ToString() => Format(Alphabet.Symbols, Ordinal);

    private static string Format(string symbols, int remaining)
        => int.DivRem(remaining - 1, symbols.Length) switch {
            ( > 0 and var next, var letter) => Format(symbols, next) + symbols[letter],
            (_, var letter) => symbols[letter].ToString(),
        };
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

        public static Seq<TitleField> All => toSeq<TitleField>(Items).Strict();
        public static Seq<TitleField> Mandatory => toSeq<TitleField>(Items.Where(static field => field.Obligation is Obligation.Mandatory)).Strict();
        public static Seq<TitleField> Optional => toSeq<TitleField>(Items.Where(static field => field.Obligation is Obligation.Optional)).Strict();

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
            string or LocalDate => None,
        });

    public Option<LocalDate> IssueDate
        => Values.Find(TitleField.Iso7200.DateOfIssue).Bind(static value => value switch {
            LocalDate date => Some(date),
            string or RevisionIndex => None,
        });

    public Fin<TitleBlock> With(TitleField field, string text)
        => Fields.Contains(field)
            ? ReadField(field, Alphabet, Some(text)).Map(value => new TitleBlock(Fields, Alphabet,
                value.Match(Some: held => Values.AddOrUpdate(field, held), None: () => Values.Remove(field))))
            : new DraftingReason.TitleUnknown([field]);

    public Fin<TitleBlock> NextIssue(LocalDate issueDate) {
        TitleField revision = TitleField.Iso7200.RevisionIndex;
        TitleField date = TitleField.Iso7200.DateOfIssue;
        Seq<TitleField> unknown = Seq(revision, date).Filter(field => !Fields.Contains(field));
        return unknown.IsEmpty
            ? Revision.Match<Fin<RevisionIndex>>(Some: static current => current.Next(), None: () => RevisionIndex.First(Alphabet))
                .Map(next => new TitleBlock(Fields, Alphabet, Values.AddOrUpdate(revision, next).AddOrUpdate(date, issueDate)))
            : new DraftingReason.TitleUnknown(unknown);
    }

    [MethodShape]
    public static Fin<TitleBlock> Validated(Seq<TitleField> fields, RevisionAlphabet alphabet, HashMap<TitleField, string> entries) {
        Seq<TitleField> declared = fields.Strict();
        HashSet<TitleField> allowed = [.. declared];
        Seq<string> duplicates = toSeq(declared.GroupBy(static field => field.Name, StringComparer.OrdinalIgnoreCase)
            .Where(static group => group.Skip(1).Any())
            .Select(static group => group.Key)).Strict();
        Seq<TitleField> unknown = toSeq(entries.Keys.Where(field => !allowed.Contains(field))).Strict();
        return (guard<Error>(duplicates.IsEmpty, () => new DraftingReason.Repeated(duplicates)).ToFin(),
                declared.Traverse(field => ReadField(field, alphabet, entries.Find(field)).Map(value => value.Map(held => (field, held)))).As(),
                guard<Error>(unknown.IsEmpty, () => new DraftingReason.TitleUnknown(unknown)).ToFin())
            .Apply((_, values, _) => new TitleBlock(declared, alphabet, toHashMap(values.Somes()))).As();
    }

    private static Fin<Option<TitleValue>> ReadField(TitleField field, RevisionAlphabet alphabet, Option<string> value)
        => value.Map(static text => text.Trim()).Filter(static text => text.Length > 0).Match<Fin<Option<TitleValue>>>(
            Some: text => field.Read(alphabet, text).Map(static held => Some(held)).MapFail(error => new DraftingReason.TitleInvalid(field, error)),
            None: () => field.Obligation is Obligation.Optional ? Option<TitleValue>.None : new DraftingReason.TitleMissing(field));
}
