using System.Buffers;
using System.Globalization;
using System.Numerics;
using Rhino;

namespace Rasm.RhinoCommon.Document.Files;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[ValidationError<Fault<RhinoReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class NamePart {
    internal static readonly SearchValues<char> s_reserved = SearchValues.Create([.. """*/:<"?>\|""", .. Enumerable.Range(0, 32).Select(static code => (char)code)]);

    public static NamePart Ordinal(int position) => new(position.ToString(CultureInfo.InvariantCulture));

    public static Fin<NamePart> Validated(string value) => TryCreate(value, out NamePart? part, out Fault<RhinoReason>? fault) ? part : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value) {
        ReadOnlySpan<char> trimmed = value.AsSpan().Trim();
        value = string.Create(trimmed.Length, trimmed, static (target, source) => source.ReplaceAny(target, s_reserved, '_'));
        validationError = trimmed.Trim('.').IsEmpty ? Fault.Of(RhinoReason.Unqualified, value) : null;
    }
}

[ValueObject<string>]
[ValidationError<Fault<RhinoReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class FileExtension {
    internal const char Mark = '.';

    public static Fin<FileExtension> Validated(string value) => TryCreate(value, out FileExtension? extension, out Fault<RhinoReason>? fault) ? extension : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = value is [Mark, _, ..] && !value.AsSpan(1).ContainsAny(NamePart.s_reserved) && !value.AsSpan(1).Contains(Mark) ? null : Fault.Of(RhinoReason.Unqualified, value);
}

[ValueObject<int>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class OutputVersion : IMinMaxValue<OutputVersion> {
    public static OutputVersion MinValue { get; } = new(1);

    public static OutputVersion MaxValue { get; } = new(int.MaxValue);

    public Fin<OutputVersion> Next() => _value < MaxValue._value ? Validated(_value + 1) : Fault.Of(RhinoReason.OutOfRange, _value);

    public static Fin<OutputVersion> Validated(int value) => TryCreate(value, out OutputVersion? version, out Fault<RhinoReason>? fault) ? version : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref int value)
        => validationError = value >= MinValue._value ? null : Fault.Of(RhinoReason.OutOfRange, value);
}

[ValueObject<int>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class SequenceNumber : IMinMaxValue<SequenceNumber> {
    public static SequenceNumber MinValue { get; } = new(0);

    public static SequenceNumber MaxValue { get; } = new(int.MaxValue);

    public static Fin<SequenceNumber> Validated(int value) => TryCreate(value, out SequenceNumber? number, out Fault<RhinoReason>? fault) ? number : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref int value)
        => validationError = value >= MinValue._value ? null : Fault.Of(RhinoReason.OutOfRange, value);
}

[RegularUnion]
public abstract partial record OutputVersioning {
    public sealed record Unversioned : OutputVersioning;

    public sealed record Pinned(OutputVersion Version) : OutputVersioning;

    public sealed record Next : OutputVersioning;
}

public sealed record OutputName(Seq<NamePart> Scope, OutputVersioning Version, Seq<NamePart> Parts, Option<SequenceNumber> Number, FileExtension Extension);

[ComplexValueObject(SkipFactoryMethods = true, DefaultStringComparison = StringComparison.Ordinal)]
public sealed partial class OutputConvention {
    private const int MostDigits = 10;

    public static OutputConvention Default { get; } = new('_', "v", 3, 4);

    public char Separator { get; }

    public string VersionMark { get; }

    public int VersionDigits { get; }

    public int SequenceDigits { get; }

    public static Fin<OutputConvention> Validated(char separator, string versionMark, int versionDigits, int sequenceDigits)
        => (Fault.Unless(separator is not FileExtension.Mark && !char.IsAsciiDigit(separator) && !NamePart.s_reserved.Contains(separator), RhinoReason.Unqualified, separator),
                Fault.Unless(!versionMark.AsSpan().ContainsAny(NamePart.s_reserved) && versionMark is not [.., >= '0' and <= '9'], RhinoReason.Unqualified, versionMark),
                Fault.Unless(versionDigits is >= 1 and <= MostDigits, RhinoReason.OutOfRange, versionDigits),
                Fault.Unless(sequenceDigits is >= 1 and <= MostDigits, RhinoReason.OutOfRange, sequenceDigits))
            .Apply((_, _, _, _) => new OutputConvention(separator, versionMark, versionDigits, sequenceDigits)).As();

    public string Compose(NamePart stem, OutputName name, Option<OutputVersion> version)
        => string.Concat([
            string.Join(Separator, [stem, .. name.Scope, .. version.ToSeq().Map(held => VersionMark + Padded((int)held, VersionDigits)), .. name.Parts]),
            .. name.Number.ToSeq().Map(held => FileExtension.Mark + Padded((int)held, SequenceDigits)),
            name.Extension,
        ]);

    public Option<OutputVersion> Latest(NamePart stem, Seq<NamePart> scope, Seq<string> entries) {
        string lead = string.Join(Separator, [stem, .. scope, VersionMark]);
        return entries.Choose(entry => Stated(lead, entry)).Max<Seq, OutputVersion>();
    }

    private Option<OutputVersion> Stated(string lead, string entry) {
        ReadOnlySpan<char> rest = entry.StartsWith(lead, StringComparison.OrdinalIgnoreCase) ? entry.AsSpan(lead.Length) : [];
        return int.TryParse(rest.IndexOfAny(Separator, FileExtension.Mark) is >= 0 and var stop ? rest[..stop] : rest, NumberStyles.None, CultureInfo.InvariantCulture, out int number)
            ? OutputVersion.Validated(number).ToOption()
            : None;
    }

    private static string Padded(int number, int digits) => number.ToString(string.Create(CultureInfo.InvariantCulture, $"D{digits}"), CultureInfo.InvariantCulture);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<RhinoReason>>]
public abstract partial record OutputFolder : IConvertible<string> {
    private const string DocumentMark = "//";

    public sealed record Absolute(string Folder) : OutputFolder;

    public sealed record BesideDocument(Seq<NamePart> Segments) : OutputFolder;

    public static Fin<OutputFolder> Validated(string value)
        => value.StartsWith(DocumentMark, StringComparison.Ordinal)
            ? toSeq(value[DocumentMark.Length..].Split(['/', '\\'], StringSplitOptions.RemoveEmptyEntries)).Traverse(NamePart.Validated).As()
                .Map(static segments => (OutputFolder)new BesideDocument(segments))
            : new Absolute(value);

    public static Fault<RhinoReason>? Validate(string? value, IFormatProvider? provider, out OutputFolder? item) {
        (Fault<RhinoReason>? rejection, item) = Fault.Validate(value, Validated, RhinoReason.Invalid);
        return rejection;
    }

    public string ToValue() => Switch(
        absolute: static absolute => absolute.Folder,
        besideDocument: static beside => DocumentMark + string.Join('/', beside.Segments));

    public Fin<string> Of(Option<string> saved)
        => Switch(saved,
            absolute: static (_, absolute) => Path.IsPathFullyQualified(absolute.Folder) ? absolute.Folder : Fault.Of(RhinoReason.Unqualified, absolute.Folder),
            besideDocument: static (documentPath, beside) => Conversions.Required(documentPath).Map(path => Path.Join([Path.GetDirectoryName(path), .. beside.Segments])));
}

[RegularUnion]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<RhinoReason>>]
public abstract partial record Stem : IConvertible<string> {
    public sealed record DocumentName : Stem;

    public sealed record Literal(NamePart Value) : Stem;

    public static Fin<Stem> Validated(string value)
        => Conversions.Present(value).Match(
            Some: static named => NamePart.Validated(named).Map(static part => (Stem)new Literal(part)),
            None: static () => new DocumentName());

    public static Fault<RhinoReason>? Validate(string? value, IFormatProvider? provider, out Stem? item) {
        (Fault<RhinoReason>? rejection, item) = Fault.Validate(value, Validated, RhinoReason.Invalid);
        return rejection;
    }

    public string ToValue() => Switch(
        documentName: static _ => "",
        literal: static literal => (string)literal.Value);

    public Fin<NamePart> Of(Option<string> saved)
        => Switch(saved,
            documentName: static (documentPath, _) => Conversions.Required(documentPath).Bind(static path => NamePart.Validated(Path.GetFileNameWithoutExtension(path))),
            literal: static (_, literal) => literal.Value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Destinations {

    // --- [RESOLUTION]

    public static IO<Seq<(OutputName Name, OutputPath Path)>> Preview(RhinoDoc document, OutputFolder folder, Stem stem, bool overwrite, OutputConvention convention, Seq<OutputName> names)
        => Planned(document, folder, stem, overwrite, convention, names).Map(static planned => planned.Placed);

    public static IO<Seq<(OutputName Name, OutputPath Path)>> Resolve(RhinoDoc document, OutputFolder folder, Stem stem, bool overwrite, OutputConvention convention, Seq<OutputName> names)
        => from planned in Planned(document, folder, stem, overwrite, convention, names)
           from created in unless(planned.Placed.IsEmpty, FilePublication.Faulted(planned.Folder, RhinoReason.Unwritable, IO.lift(() => ignore(Directory.CreateDirectory(planned.Folder))))).As()
           select planned.Placed;

    // --- [PLANNING]

    private static IO<(string Folder, Seq<(OutputName Name, OutputPath Path)> Placed)> Planned(
        RhinoDoc document, OutputFolder folder, Stem stem, bool overwrite, OutputConvention convention, Seq<OutputName> names)
        => from saved in IO.lift(() => Conversions.Present(document.Path))
           from location in IO.lift((folder.Of(saved), stem.Of(saved)).Apply(static (path, part) => (Folder: path, Stem: part)).As())
           let fresh = names.Filter(static name => name.Version is OutputVersioning.Next).Map(static name => name.Scope).Distinct()
           from entries in FilePublication.Faulted(location.Folder, RhinoReason.Unreadable, IO.lift(() =>
               !fresh.IsEmpty && Directory.Exists(location.Folder) ? toSeq(Directory.EnumerateFileSystemEntries(location.Folder)).Map(static entry => Path.GetFileName(entry)).Strict() : Seq<string>()))
           from next in IO.lift(fresh.Traverse(scope => convention.Latest(location.Stem, scope, entries)
                   .Match(Some: static top => top.Next(), None: static () => OutputVersion.MinValue)
                   .Map(version => (scope, version)))
               .As()
               .Map(static versions => toHashMap(versions)))
           from placed in IO.lift(names
               .Map(name => (Name: name, Version: name.Version.Switch(
                   (Next: next, name.Scope),
                   unversioned: static (_, _) => Option<OutputVersion>.None,
                   pinned: static (_, pinned) => Some(pinned.Version),
                   next: static (state, _) => Some(state.Next[state.Scope]))))
               .Traverse(held => OutputPath.Of(Path.Join(location.Folder, convention.Compose(location.Stem, held.Name, held.Version)))
                   .Map(path => (Name: held.Name with { Version = held.Version.Map<OutputVersioning>(static version => new OutputVersioning.Pinned(version)).IfNone(held.Name.Version) }, Path: path)))
               .As()
               .Bind(named => (
                       Conversions.Unique(named, static row => (string)row.Path, StringComparer.OrdinalIgnoreCase),
                       named.Traverse(row => Fault.Unless(overwrite || !Path.Exists(row.Path), RhinoReason.Taken, (string)row.Path)).As())
                   .Apply(static (held, _) => held)
                   .As()))
           select (location.Folder, placed);
}
