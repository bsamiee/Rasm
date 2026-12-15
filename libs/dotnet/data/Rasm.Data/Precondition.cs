using LanguageExt.Traits.Domain;
using MessagePack;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipIComparable = true)]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class Revision : DomainType<Revision, string> {
    public static Fin<Revision> From(string value) => TryCreate(value, out Revision? item, out Fault<DataReason>? fault) ? item : fault;

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => validationError = string.IsNullOrWhiteSpace(value) ? Fault.Of(DataReason.Invalid, (Type: typeof(Revision), Value: value)) : null;
}

[MessagePackObject(true)]
[UnionTag<Precondition.Absent>(0), UnionTag<Precondition.Exists>(1), UnionTag<Precondition.Matching>(2), UnionTag<Precondition.AtVersion>(3)]
public closed record Precondition {
    public sealed record Absent : Precondition;

    public sealed record Exists : Precondition;

    public sealed record Matching(Revision Revision) : Precondition;

    public sealed record AtVersion(long Version) : Precondition;
}

[MessagePackObject(true)]
[UnionTag(typeof(WriteOutcome<>.Created), 0), UnionTag(typeof(WriteOutcome<>.Deduplicated), 1)]
public closed record WriteOutcome<T>(T Value) {
    public sealed record Created(T Value) : WriteOutcome<T>(Value);

    public sealed record Deduplicated(T Value) : WriteOutcome<T>(Value);
}
