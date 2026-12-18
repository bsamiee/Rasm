using System.Text.Json.Serialization;
using LanguageExt.Traits.Domain;
using NodaTime;

namespace Rasm.Data;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PreconditionSubset {
    RevisionWrite,
    RevisionDelete,
    EventAppend,
}

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipIComparable = true)]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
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

    public Fin<Unit> MetVersion<TSubject>(Option<long> held, TSubject subject)
        => this switch {
            Absent => Fault.Unless(held.IsNone, DataReason.Taken, subject),
            Exists => Fault.Unless(held.IsSome, DataReason.NotFound, subject),
            AtVersion { Version: var version } => Fault.Unless(
                held.IfNone(0L) == version,
                DataReason.Conflict,
                (Subject: subject, When: this, Held: held)),
            Matching => Fault.Of(DataReason.Unsupported, (Subject: subject, When: this)),
        };

    public Fin<Unit> Validate(PreconditionSubset subset)
        => (subset, this) switch {
            (PreconditionSubset.RevisionWrite, Absent or Exists or Matching) => unit,
            (PreconditionSubset.RevisionWrite, AtVersion) => Fault.Of(DataReason.Unsupported, this),
            (PreconditionSubset.RevisionDelete, Exists or Matching) => unit,
            (PreconditionSubset.RevisionDelete, Absent) => Fault.Of(DataReason.Invalid, this),
            (PreconditionSubset.RevisionDelete, AtVersion) => Fault.Of(DataReason.Unsupported, this),
            (PreconditionSubset.EventAppend, Absent or Exists or AtVersion { Version: >= 0 }) => unit,
            (PreconditionSubset.EventAppend, AtVersion) => Fault.Of(DataReason.Invalid, this),
            (PreconditionSubset.EventAppend, Matching) => Fault.Of(DataReason.Unsupported, this),
        };

    public static Fin<Unit> Validate(Option<Precondition> when, PreconditionSubset subset) => when.Traverse(stated => stated.Validate(subset)).As().Map(static _ => unit);

    internal static Fin<Unit> Revisioned(Option<Precondition> when) => Validate(when, PreconditionSubset.RevisionWrite);

    internal static Operation<TResult> Change<T, TResult>(Option<Precondition> when, Func<Fin<T>> prepare, Func<StoreInterpreter, T, Fin<IO<IO<TResult>>>> apply)
        => new(
            when.IsNone ? Replay.Idempotent : Replay.Atomic,
            () => {
                Fin<T> prepared = (Validate(when, PreconditionSubset.RevisionWrite), prepare()).Apply(static (_, value) => value).As();
                return PreparedPlan.Of(
                    prepared.Map(static _ => unit),
                    (target, scope, _) => (
                            Scope.Writable(scope),
                            MatchingAllowed(target, scope, when),
                            prepared)
                        .Apply(static (_, _, value) => value)
                        .As()
                        .Bind(value => apply(target, value)));
            });

    internal static Fin<Unit> MatchingAllowed(StoreInterpreter target, Option<Scope> scope, Option<Precondition> when)
        => Fault.Unless(
            !scope.Exists(static held => held is Scope.Batch) || !when.Exists(static held => held is Matching) || target.Capabilities.HasFlag(StoreCapabilities.BatchMatching),
            DataReason.Unsupported,
            (Engine: target.GetType(), Scope: scope, When: when));

    internal static Operation<bool> Delete(Option<Precondition> when, Func<StoreInterpreter, Fin<IO<IO<bool>>>> delete)
        => new(
            when.IsNone ? Replay.Idempotent : Replay.Atomic,
            () => {
                Fin<Unit> prepared = Validate(when, PreconditionSubset.RevisionDelete);
                return PreparedPlan.Of(
                    prepared,
                    (target, scope, _) => (
                            Scope.Writable(scope),
                            MatchingAllowed(target, scope, when),
                            prepared)
                        .Apply(static (_, _, _) => unit)
                        .As()
                        .Bind(_ => delete(target)));
            });

    internal static Fin<Unit> Deleting(Option<Precondition> when) => Validate(when, PreconditionSubset.RevisionDelete);
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record WriteOutcome<T>(T Value) {
    public sealed record Created(T Value) : WriteOutcome<T>(Value);

    public sealed record Deduplicated(T Value) : WriteOutcome<T>(Value);
}
