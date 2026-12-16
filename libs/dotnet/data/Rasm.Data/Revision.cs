using System.Text.Json.Serialization;
using LanguageExt.Traits.Domain;
using NodaTime;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<Revision, string, Fault<DataReason>>))]
public sealed partial class Revision : DomainType<Revision, string> {
    public static Fin<Revision> From(string value) => TryCreate(value, out Revision? item, out Fault<DataReason>? fault) ? item : fault;

    public string To() => _value;

    public static Revision Of(ContentDigest digest) => new(digest.Hex);

    public static Revision Next(Instant at) => new(Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()).ToString("D"));

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => validationError = string.IsNullOrWhiteSpace(value) ? Fault.Of(DataReason.Invalid, (Type: typeof(Revision), Value: value)) : null;
}

[TypeShape(InferClosedTypePolymorphism = true)]
[JsonPolymorphic]
[JsonDerivedType(typeof(Absent), nameof(Absent))]
[JsonDerivedType(typeof(Exists), nameof(Exists))]
[JsonDerivedType(typeof(Matching), nameof(Matching))]
[JsonDerivedType(typeof(AtVersion), nameof(AtVersion))]
public closed record Precondition {
    public sealed record Absent : Precondition;

    public sealed record Exists : Precondition;

    public sealed record Matching(Revision Revision) : Precondition;

    public sealed record AtVersion(long Version) : Precondition;

    public Fin<Unit> Met<TSubject>(Option<Revision> held, TSubject subject)
        => this switch {
            Absent => Fault.Unless(held.IsNone, DataReason.Taken, subject),
            Exists => Fault.Unless(held.IsSome, DataReason.NotFound, subject),
            Matching { Revision: var revision } => Fault.Unless(
                held == Some(revision),
                held.IsSome ? DataReason.Conflict : DataReason.NotFound,
                (Subject: subject, Revision: revision)),
            AtVersion => Fault.Of(DataReason.Unsupported, (Subject: subject, When: this)),
        };

    internal static Fin<Unit> Revisioned(Option<Precondition> when) => Fault.Unless(when.ForAll(static stated => stated is not AtVersion), DataReason.Unsupported, when);

    internal static Operation<TResult> Change<T, TResult>(Option<Precondition> when, Func<Fin<T>> prepare, Func<StoreInterpreter, T, Fin<IO<IO<TResult>>>> apply) {
        Fin<T> input = Revisioned(when).Bind(_ => prepare());
        return new(
            when.IsNone ? Replay.Idempotent : Replay.Atomic,
            (target, scope, _) =>
                from writable in Scope.Writable(scope)
                from supported in MatchingAllowed(target, scope, when)
                from value in input
                from plan in apply(target, value)
                select plan);
    }

    internal static Fin<Unit> MatchingAllowed(StoreInterpreter target, Option<Scope> scope, Option<Precondition> when)
        => Fault.Unless(
            !scope.Exists(static held => held is Scope.Batch) || !when.Exists(static held => held is Matching) || target.Capabilities.HasFlag(StoreCapabilities.BatchMatching),
            DataReason.Unsupported,
            (Engine: target.GetType(), Scope: scope, When: when));

    internal static Operation<bool> Delete(Option<Precondition> when, Func<StoreInterpreter, Fin<IO<IO<bool>>>> delete)
        => Change(when, () => Deleting(when), (target, _) => delete(target));

    internal static Fin<Unit> Deleting(Option<Precondition> when) => Fault.Unless(when.ForAll(static stated => stated is not Absent), DataReason.Invalid, when);
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record WriteOutcome<T>(T Value) {
    public sealed record Created(T Value) : WriteOutcome<T>(Value);

    public sealed record Deduplicated(T Value) : WriteOutcome<T>(Value);
}
