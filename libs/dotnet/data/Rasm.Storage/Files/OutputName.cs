using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;
using LanguageExt.Traits.Domain;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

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

[Description("How names are joined and numbered. As text it reads as the end of such a name, _v000.0000 for version 1 and frame 1 as _v001.0001")]
[ComplexValueObject(DefaultStringComparison = StringComparison.Ordinal)]
[ValidationError<Fault<StorageReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[TypeShape(Marshaler = typeof(KeyMarshaler<OutputConvention, string, Fault<StorageReason>>))]
public sealed partial class OutputConvention {
    private static readonly int s_precision = int.MaxValue.ToString(CultureInfo.InvariantCulture).Length;

    public static OutputConvention Default { get; } = new('_', "v", 3, 4);

    public char Separator { get; }

    public string VersionMark { get; }

    public int VersionDigits { get; }

    public int SequenceDigits { get; }

    public static Fin<OutputConvention> From(char separator, string versionMark, int versionDigits, int sequenceDigits)
        => TryCreate(separator, versionMark, versionDigits, sequenceDigits, out OutputConvention? convention, out Fault<StorageReason>? fault) ? convention : fault;

    public static Fin<OutputConvention> From(string text)
        => Written.Match(text) is { Success: true, Groups: var parts }
            ? From(text[0], parts["mark"].Value, parts["version"].Length, parts["number"].Length)
            : Fault.Of(StorageReason.Invalid, text);

    public static Fault<StorageReason>? Validate(string? value, IFormatProvider? provider, out OutputConvention? item) {
        (Fault<StorageReason>? rejection, item) = Fault.Validate(value, From, StorageReason.Invalid);
        return rejection;
    }

    public string ToValue() => $"{Separator}{VersionMark}{Padded(0, VersionDigits)}{FileExtension.Mark}{Padded(0, SequenceDigits)}";

    [GeneratedRegex(@"\A[^.](?<mark>.*?)(?<version>0+)\.(?<number>0+)\z", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture)]
    private static partial Regex Written { get; }

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref char separator, ref string versionMark, ref int versionDigits, ref int sequenceDigits)
        => validationError = Fault.Rejection(
            (Fault.Unless(separator is not FileExtension.Mark && !char.IsAsciiDigit(separator) && !NamePart.s_reserved.Contains(separator), StorageReason.Invalid,
                    (Member: nameof(Separator), Value: separator)),
                Fault.Unless(!versionMark.AsSpan().ContainsAny(NamePart.s_reserved) && versionMark is not [.., >= '0' and <= '9'], StorageReason.Invalid,
                    (Member: nameof(VersionMark), Value: versionMark)),
                Fault.Unless(versionDigits > 0 && versionDigits <= s_precision, StorageReason.Invalid,
                    (Member: nameof(VersionDigits), Value: versionDigits)),
                Fault.Unless(sequenceDigits > 0 && sequenceDigits <= s_precision, StorageReason.Invalid,
                    (Member: nameof(SequenceDigits), Value: sequenceDigits)))
                .Apply(static (_, _, _, _) => unit)
                .As(),
            StorageReason.Invalid);

    internal Fin<(OutputName Name, FilePath Path)> Placed(FolderPath folder, NamePart stem, OutputName name, Option<OutputVersion> version)
        => NamePart.From(string.Concat([
                string.Join(Separator, [
                    Lead(stem, name.Scope),
                    .. version.ToSeq().Map(held => VersionMark + Padded(held.To(), VersionDigits)),
                    .. name.Parts.Map(static part => part.To()),
                ]),
                .. name.Number.ToSeq().Map(held => FileExtension.Mark + Padded(held.To(), SequenceDigits)),
            ]))
            .Map(part => (
                Name: name with { Version = version.Map<OutputVersioning>(static held => new OutputVersioning.Pinned(held)).IfNone(name.Version) },
                Path: folder[part, name.Extension]));

    internal FrozenDictionary<string, OutputVersion> Versions(FrozenSet<string> leads, Seq<string> entries)
        => (leads.Count is 0 ? Seq<string>() : entries).AsEnumerable()
            .SelectMany(entry => Versions(entry, leads))
            .AggregateBy(static row => row.Scope, OutputVersion.MinValue, static (top, row) => row.Version.To() > top.To() ? row.Version : top, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);

    internal string Lead(NamePart stem, Seq<NamePart> scope) => string.Join(Separator, [stem.To(), .. scope.Map(static part => part.To())]);

    private static string Padded(int number, int minimum)
        => number.ToString(new string('0', minimum), CultureInfo.InvariantCulture);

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
        OutputConvention rules = convention.IfNone(OutputConvention.Default);
        FrozenSet<string> leads = names.Filter(static row => row.Name.Version is OutputVersioning.Next)
            .Map(row => rules.Lead(row.Stem, row.Name.Scope)).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        return from entries in leads.Count > 0 || mode is FileWriteMode.CreateNew
                   ? NativeFiles.OffUi(NativeFiles.Answered(
                       folder,
                       IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder)).Map(static entry => Path.GetFileName(entry)).Strict())
                           | @catch(NativeFiles.Missing, static _ => IO.pure(Seq<string>()))))
                   : IO.pure(Seq<string>())
               from limit in NativeFiles.OffUi(IO.lift(() => NativeFiles.MaxNameBytes(folder)))
               let versions = rules.Versions(leads, entries)
               from placed in IO.lift(names.Traverse(row => row.Name.Resolved(versions, rules.Lead(row.Stem, row.Name.Scope))
                   .Bind(version => rules.Placed(folder, row.Stem, row.Name, version))).As())
               from valid in IO.lift(Validate(
                   placed,
                   mode switch {
                       FileWriteMode.CreateNew => entries.ToFrozenSet(StringComparer.OrdinalIgnoreCase),
                       FileWriteMode.Overwrite => [],
                   },
                   limit))
               select placed;
    }

    private Fin<Option<OutputVersion>> Resolved(FrozenDictionary<string, OutputVersion> versions, string lead)
        => Version switch {
            OutputVersioning.Unversioned => Option<OutputVersion>.None,
            OutputVersioning.Pinned { Version: var pinned } => Some(pinned),
            OutputVersioning.Next => versions.TryGetValue(lead, out OutputVersion? previous) ? previous.Next().Map(Some) : Some(OutputVersion.MinValue),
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
