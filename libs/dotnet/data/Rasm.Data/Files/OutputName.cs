using System.Globalization;
using System.Numerics;
using System.Text;
using LanguageExt.Traits.Domain;
using Mono.Unix.Native;

namespace Rasm.Data.Files;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<int>]
[ValidationError<Fault<DataReason>>]
public sealed partial class OutputVersion : DomainType<OutputVersion, int>, IMinMaxValue<OutputVersion> {
    public static OutputVersion MinValue { get; } = new(1);

    public static OutputVersion MaxValue { get; } = new(int.MaxValue);

    public Fin<OutputVersion> Next() => this == MaxValue ? Fault.Of(DataReason.Invalid, (Type: typeof(OutputVersion), Value: _value)) : From(_value + 1);

    public static Fin<OutputVersion> From(int value) => TryCreate(value, out OutputVersion? version, out Fault<DataReason>? fault) ? version : fault;

    public int To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref int value)
        => validationError = value >= MinValue._value ? null : Fault.Of(DataReason.Invalid, (Type: typeof(OutputVersion), Value: value));
}

[ValueObject<int>]
[ValidationError<Fault<DataReason>>]
public sealed partial class SequenceNumber : DomainType<SequenceNumber, int>, IMinMaxValue<SequenceNumber> {
    public static SequenceNumber MinValue { get; } = new(0);

    public static SequenceNumber MaxValue { get; } = new(int.MaxValue);

    public static Fin<SequenceNumber> From(int value) => TryCreate(value, out SequenceNumber? number, out Fault<DataReason>? fault) ? number : fault;

    public int To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref int value)
        => validationError = value >= MinValue._value ? null : Fault.Of(DataReason.Invalid, (Type: typeof(SequenceNumber), Value: value));
}

public closed record OutputVersioning {
    public sealed record Unversioned : OutputVersioning;

    public sealed record Pinned(OutputVersion Version) : OutputVersioning;

    public sealed record Next : OutputVersioning;
}

[ComplexValueObject(DefaultStringComparison = StringComparison.Ordinal)]
[ValidationError<Fault<DataReason>>]
public sealed partial class OutputConvention {
    public static OutputConvention Default { get; } = new('_', "v", 3, 4);

    public char Separator { get; }

    public string VersionMark { get; }

    public int VersionDigits { get; }

    public int SequenceDigits { get; }

    public static Fin<OutputConvention> From(char separator, string versionMark, int versionDigits, int sequenceDigits)
        => TryCreate(separator, versionMark, versionDigits, sequenceDigits, out OutputConvention? convention, out Fault<DataReason>? fault) ? convention : fault;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref char separator, ref string versionMark, ref int versionDigits, ref int sequenceDigits)
        => validationError = Fault.Rejection(
            (Fault.Unless(separator is not FileExtension.Mark && !char.IsAsciiDigit(separator) && !NamePart.s_reserved.Contains(separator), DataReason.Invalid,
                    (Member: nameof(Separator), Value: separator)),
                Fault.Unless(!versionMark.AsSpan().ContainsAny(NamePart.s_reserved) && versionMark is not [.., >= '0' and <= '9'], DataReason.Invalid,
                    (Member: nameof(VersionMark), Value: versionMark)),
                Fault.Unless(versionDigits > 0 && versionDigits <= OutputVersion.MaxValue.To().ToString(CultureInfo.InvariantCulture).Length, DataReason.Invalid,
                    (Member: nameof(VersionDigits), Value: versionDigits)),
                Fault.Unless(sequenceDigits > 0 && sequenceDigits <= SequenceNumber.MaxValue.To().ToString(CultureInfo.InvariantCulture).Length, DataReason.Invalid,
                    (Member: nameof(SequenceDigits), Value: sequenceDigits)))
                .Apply(static (_, _, _, _) => unit)
                .As(),
            DataReason.Invalid);

    internal string Composed(NamePart stem, OutputName name, Option<OutputVersion> version)
        => string.Concat([
            string.Join(Separator, [
                stem.To(),
                .. name.Scope.Map(static part => part.To()),
                .. version.ToSeq().Map(held => VersionMark + held.To().ToString(new string('0', VersionDigits), CultureInfo.InvariantCulture)),
                .. name.Parts.Map(static part => part.To()),
            ]),
            .. name.Number.ToSeq().Map(held => FileExtension.Mark + held.To().ToString(new string('0', SequenceDigits), CultureInfo.InvariantCulture)),
        ]);

    internal Fin<(OutputName Name, FilePath Path)> Placed(FolderPath folder, NamePart stem, OutputName name, Option<OutputVersion> version)
        => NamePart.From(Composed(stem, name, version))
            .Map(part => (Name: name with { Version = version.Map<OutputVersioning>(static held => new OutputVersioning.Pinned(held)).IfNone(name.Version) }, Path: folder[part, name.Extension]));

    internal Option<OutputVersion> Latest(NamePart stem, Seq<NamePart> scope, Seq<string> entries) {
        string lead = string.Join(Separator, [stem.To(), .. scope.Map(static part => part.To()), VersionMark]);
        return entries
            .Choose(entry => entry.StartsWith(lead, StringComparison.OrdinalIgnoreCase)
                && entry.AsSpan(lead.Length) is var rest
                && int.TryParse(rest.IndexOfAny(Separator, FileExtension.Mark) is >= 0 and var stop ? rest[..stop] : rest, NumberStyles.None, CultureInfo.InvariantCulture,
                    out int number)
                    ? OutputVersion.From(number).ToOption()
                    : None)
            .Max<Seq, OutputVersion>();
    }
}

public sealed record OutputName(Seq<NamePart> Scope, OutputVersioning Version, Seq<NamePart> Parts, Option<SequenceNumber> Number, FileExtension Extension) {
    public static IO<Seq<(OutputName Name, FilePath Path)>> Plan(FolderPath folder, NamePart stem, Seq<OutputName> names, Option<OutputConvention> convention = default,
        FileWriteMode mode = FileWriteMode.CreateNew)
        => from entries in names.Exists(static name => name.Version is OutputVersioning.Next) || mode is FileWriteMode.CreateNew
               ? FilePublication.Answered(folder, IO.lift(() => toSeq(Directory.EnumerateFileSystemEntries(folder)).Map(static entry => Path.GetFileName(entry)).Strict())
                   .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<string>())))
               : IO.pure(Seq<string>())
           from limit in OperatingSystem.IsWindows()
               ? IO.pure(Option<long>.None)
               : IO.lift(() => Some(Syscall.pathconf(Mounted(folder), PathconfName._PC_NAME_MAX)).Filter(static held => held > 0))
           let taken = entries.ToFrozenSet(StringComparer.OrdinalIgnoreCase)
           let rules = convention.IfNone(OutputConvention.Default)
           from placed in IO.lift(names
               .Filter(static name => name.Version is OutputVersioning.Next)
               .Map(static name => name.Scope)
               .Distinct()
               .Traverse(scope => rules.Latest(stem, scope, entries).Map(static top => top.Next()).IfNone(OutputVersion.MinValue).Map(version => (Scope: scope, Version: version)))
               .As()
               .Map(static versions => toHashMap(versions))
               .Bind(Fin<Seq<(OutputName Name, FilePath Path)>> (next) => names
                   .Map(name => (Name: name, Version: name.Version switch {
                       OutputVersioning.Unversioned => Option<OutputVersion>.None,
                       OutputVersioning.Pinned { Version: var pinned } => Some(pinned),
                       OutputVersioning.Next => next.Find(name.Scope),
                   }))
                   .Traverse(held => rules.Placed(folder, stem, held.Name, held.Version))
                   .As())
               .Bind(Fin<Seq<(OutputName Name, FilePath Path)>> (named) => (
                       toSeq(named.CountBy(static row => row.Path.To(), StringComparer.OrdinalIgnoreCase))
                           .Traverse(static count => Fault.Unless(count.Value is 1, DataReason.Invalid, (Path: count.Key, Names: count.Value)))
                           .As(),
                       named.Traverse(row => Fault.Unless(mode switch {
                           FileWriteMode.Overwrite => true,
                           FileWriteMode.CreateNew => !taken.Contains(Path.GetFileName(row.Path.To())),
                       }, DataReason.Taken, row.Path))
                           .As(),
                       named.Traverse(row => Fault.Unless(
                               limit.ForAll(held => Encoding.UTF8.GetByteCount(Path.GetFileName(row.Path.To().AsSpan())) <= held),
                               DataReason.Invalid,
                               (row.Path, Limit: limit)))
                           .As())
                   .Apply((_, _, _) => named)
                   .As()))
           select placed;

    private static string Mounted(string folder)
        => (Directory.Exists(folder), Path.GetDirectoryName(folder)) switch {
            (false, { } parent) => Mounted(parent),
            _ => folder,
        };
}
