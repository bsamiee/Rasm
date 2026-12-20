using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Text;
using LanguageExt.Traits.Domain;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Files;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<int>]
[ValidationError<Fault<StorageReason>>]
[TypeShape(Marshaler = typeof(NullableKeyMarshaler<OutputVersion, int, Fault<StorageReason>>))]
public sealed partial class OutputVersion : DomainType<OutputVersion, int>, IMinMaxValue<OutputVersion> {
    public static OutputVersion MinValue { get; } = new(1);

    public static OutputVersion MaxValue { get; } = new(int.MaxValue);

    public Fin<OutputVersion> Next() => this == MaxValue ? Fault.Of(StorageReason.Invalid, (Type: typeof(OutputVersion), Value: _value)) : From(_value + 1);

    public static Fin<OutputVersion> From(int value) => TryCreate(value, out OutputVersion? version, out Fault<StorageReason>? fault) ? version : fault;

    public int To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref int value)
        => validationError = value >= MinValue._value ? null : Fault.Of(StorageReason.Invalid, (Type: typeof(OutputVersion), Value: value));
}

[ValueObject<int>]
[ValidationError<Fault<StorageReason>>]
[TypeShape(Marshaler = typeof(NullableKeyMarshaler<SequenceNumber, int, Fault<StorageReason>>))]
public sealed partial class SequenceNumber : DomainType<SequenceNumber, int>, IMinMaxValue<SequenceNumber> {
    public static SequenceNumber MinValue { get; } = new(0);

    public static SequenceNumber MaxValue { get; } = new(int.MaxValue);

    public static Fin<SequenceNumber> From(int value) => TryCreate(value, out SequenceNumber? number, out Fault<StorageReason>? fault) ? number : fault;

    public int To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref int value)
        => validationError = value >= MinValue._value ? null : Fault.Of(StorageReason.Invalid, (Type: typeof(SequenceNumber), Value: value));
}

public closed record OutputVersioning {
    public sealed record Unversioned : OutputVersioning;

    public sealed record Pinned(OutputVersion Version) : OutputVersioning;

    public sealed record Next : OutputVersioning;
}

[ComplexValueObject(DefaultStringComparison = StringComparison.Ordinal)]
[ValidationError<Fault<StorageReason>>]
public sealed partial class OutputConvention {
    private static readonly ImmutableArray<string> s_digits = [
        .. Enumerable.Range(0, int.Max(
                OutputVersion.MaxValue.To().ToString(CultureInfo.InvariantCulture).Length,
                SequenceNumber.MaxValue.To().ToString(CultureInfo.InvariantCulture).Length) + 1)
            .Select(static count => string.Create(CultureInfo.InvariantCulture, $"D{count}")),
    ];

    public static OutputConvention Default { get; } = new('_', "v", 3, 4);

    public char Separator { get; }

    public string VersionMark { get; }

    public int VersionDigits { get; }

    public int SequenceDigits { get; }

    public static Fin<OutputConvention> From(char separator, string versionMark, int versionDigits, int sequenceDigits)
        => TryCreate(separator, versionMark, versionDigits, sequenceDigits, out OutputConvention? convention, out Fault<StorageReason>? fault) ? convention : fault;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref char separator, ref string versionMark, ref int versionDigits, ref int sequenceDigits)
        => validationError = Fault.Rejection(
            (Fault.Unless(separator is not FileExtension.Mark && !char.IsAsciiDigit(separator) && !NamePart.s_reserved.Contains(separator), StorageReason.Invalid,
                    (Member: nameof(Separator), Value: separator)),
                Fault.Unless(!versionMark.AsSpan().ContainsAny(NamePart.s_reserved) && versionMark is not [.., >= '0' and <= '9'], StorageReason.Invalid,
                    (Member: nameof(VersionMark), Value: versionMark)),
                Fault.Unless(versionDigits > 0 && versionDigits < s_digits.Length, StorageReason.Invalid,
                    (Member: nameof(VersionDigits), Value: versionDigits)),
                Fault.Unless(sequenceDigits > 0 && sequenceDigits < s_digits.Length, StorageReason.Invalid,
                    (Member: nameof(SequenceDigits), Value: sequenceDigits)))
                .Apply(static (_, _, _, _) => unit)
                .As(),
            StorageReason.Invalid);

    internal string Composed(NamePart stem, OutputName name, Option<OutputVersion> version)
        => string.Concat([
            string.Join(Separator, [
                Lead(stem, name.Scope),
                .. version.ToSeq().Map(held => VersionMark + held.To().ToString(s_digits[VersionDigits], CultureInfo.InvariantCulture)),
                .. name.Parts.Map(static part => part.To()),
            ]),
            .. name.Number.ToSeq().Map(held => FileExtension.Mark + held.To().ToString(s_digits[SequenceDigits], CultureInfo.InvariantCulture)),
        ]);

    internal Fin<(OutputName Name, FilePath Path)> Placed(FolderPath folder, NamePart stem, OutputName name, Option<OutputVersion> version)
        => NamePart.From(Composed(stem, name, version))
            .Map(part => (
                Name: name with { Version = version.Map<OutputVersioning>(static held => new OutputVersioning.Pinned(held)).IfNone(name.Version) },
                Path: folder[part, name.Extension]));

    internal Fin<HashMap<(NamePart Stem, Seq<NamePart> Scope), OutputVersion>> Versions(Seq<(NamePart Stem, Seq<NamePart> Scope)> scopes, Seq<string> entries) {
        Seq<((NamePart Stem, Seq<NamePart> Scope) Scope, string Lead)> scoped = scopes.Map(scope => (Scope: scope, Lead: Lead(scope.Stem, scope.Scope))).Strict();
        FrozenSet<string> selected = scoped.Map(static row => row.Lead).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        FrozenDictionary<string, OutputVersion> latest = (selected.Count is 0 ? [] : entries).AsEnumerable()
            .SelectMany(entry => Versions(entry, selected))
            .AggregateBy(static row => row.Scope, OutputVersion.MinValue, static (top, row) => row.Version.To() > top.To() ? row.Version : top, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);
        return scoped.Traverse(row => (latest.TryGetValue(row.Lead, out OutputVersion? top) ? top.Next() : OutputVersion.MinValue)
            .Map(version => (row.Scope, version))).As().Map(static versions => toHashMap(versions));
    }

    private string Lead(NamePart stem, Seq<NamePart> scope) => string.Join(Separator, [stem.To(), .. scope.Map(static part => part.To())]);

    private IEnumerable<(string Scope, OutputVersion Version)> Versions(string entry, FrozenSet<string> selected)
        => Enumerable.Range(0, entry.Length)
            .Where(index => entry[index] == Separator && selected.GetAlternateLookup<ReadOnlySpan<char>>().Contains(entry.AsSpan(0, index))
                && entry.AsSpan(index + 1).StartsWith(VersionMark, StringComparison.OrdinalIgnoreCase))
            .SelectMany(index => Parsed(entry, index).ToSeq());

    private Option<(string Scope, OutputVersion Version)> Parsed(string entry, int index) {
        ReadOnlySpan<char> rest = entry.AsSpan(index + 1 + VersionMark.Length);
        ReadOnlySpan<char> digits = rest.IndexOfAny(Separator, FileExtension.Mark) is >= 0 and var stop ? rest[..stop] : rest;
        return int.TryParse(digits, NumberStyles.None, CultureInfo.InvariantCulture, out int number)
            ? OutputVersion.From(number).ToOption().Map(version => (Scope: entry[..index], Version: version))
            : None;
    }
}

public sealed record OutputName(Seq<NamePart> Scope, OutputVersioning Version, Seq<NamePart> Parts, Option<SequenceNumber> Number, FileExtension Extension) {
    public static IO<Seq<(OutputName Name, FilePath Path)>> Plan(FolderPath folder, NamePart stem, Seq<OutputName> names, Option<OutputConvention> convention = default,
        FileWriteMode mode = FileWriteMode.CreateNew) => Plan(folder, names.Map(name => (stem, name)), convention, mode);

    public static IO<Seq<(OutputName Name, FilePath Path)>> Plan(FolderPath folder, Seq<(NamePart Stem, OutputName Name)> names,
        Option<OutputConvention> convention = default, FileWriteMode mode = FileWriteMode.CreateNew) {
        Seq<(NamePart Stem, Seq<NamePart> Scope)> scopes = names.Filter(static row => row.Name.Version is OutputVersioning.Next)
            .Map(static row => (row.Stem, row.Name.Scope)).Distinct().Strict();
        OutputConvention rules = convention.IfNone(OutputConvention.Default);
        return from entries in !scopes.IsEmpty || mode is FileWriteMode.CreateNew
                   ? FilePublication.OffUi(FilePublication.Answered(
                       folder,
                       IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder)).Map(static entry => Path.GetFileName(entry)).Strict())
                           | @catch(FilePublication.Missing, static _ => IO.pure(Seq<string>()))))
                   : IO.pure(Seq<string>())
               from limit in FilePublication.OffUi(FilePublication.MaxNameBytes(folder))
               from versions in IO.lift(rules.Versions(scopes, entries))
               from placed in IO.lift(names.Traverse(row => rules.Placed(folder, row.Stem, row.Name, row.Name.Resolved(versions.Find((row.Stem, row.Name.Scope))))).As())
               from valid in IO.lift(Validate(
                   placed,
                   mode switch {
                       FileWriteMode.CreateNew => entries.ToFrozenSet(StringComparer.OrdinalIgnoreCase),
                       FileWriteMode.Overwrite => [],
                   },
                   limit))
               select placed;
    }

    private Option<OutputVersion> Resolved(Option<OutputVersion> next)
        => Version switch {
            OutputVersioning.Unversioned => None,
            OutputVersioning.Pinned { Version: var pinned } => Some(pinned),
            OutputVersioning.Next => next,
        };

    private static Fin<Unit> Validate(Seq<(OutputName Name, FilePath Path)> placed, FrozenSet<string> taken, Option<long> limit)
        => (toSeq(placed.CountBy(static row => row.Path.To(), StringComparer.OrdinalIgnoreCase))
                .Traverse(static count => Fault.Unless(count.Value is 1, StorageReason.Invalid, (Path: count.Key, Names: count.Value)))
                .As(),
            placed.Traverse(row => Available(row.Path, taken, limit)).As())
            .Apply(static (_, _) => unit)
            .As();

    private static Fin<Unit> Available(FilePath path, FrozenSet<string> taken, Option<long> limit) {
        string name = Path.GetFileName(path.To());
        return (Fault.Unless(!taken.Contains(name), StorageReason.Taken, path),
                Fault.Unless(limit.ForAll(bytes => Encoding.UTF8.GetByteCount(name) <= bytes), StorageReason.Invalid, (Path: path, Limit: limit)))
            .Apply(static (_, _) => unit)
            .As();
    }
}
