using System.ComponentModel;
using System.Text.Json.Serialization;
using LanguageExt.Traits.Domain;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<string>(SkipIComparable = true)]
[ValidationError<Fault<StorageReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<Revision, string, Fault<StorageReason>>))]
public sealed partial class Revision : DomainType<Revision, string> {
    public static Fin<Revision> From(string value) => TryCreate(value, out Revision? item, out Fault<StorageReason>? fault) ? item : fault;

    public string To() => _value;

    public static Revision Of(ContentDigest digest) => new(digest.Hex);

    public static Revision Next(Instant at) => new(Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()).ToString("D"));

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref string value)
        => validationError = string.IsNullOrWhiteSpace(value) ? Fault.Of(StorageReason.Invalid, (Type: typeof(Revision), Value: value)) : null;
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

    [Description("Condition of a write that keeps this mode, so a new file never takes the place of one that stands")]
    public static Option<Precondition> Of(FileWriteMode mode)
        => mode switch {
            FileWriteMode.CreateNew => Some<Precondition>(new Absent()),
            FileWriteMode.Overwrite => None,
        };

    public Fin<Unit> Met<TSubject>(Option<Revision> held, TSubject subject)
        => this switch {
            Absent => Fault.Unless(held.IsNone, StorageReason.Taken, subject),
            Exists => Fault.Unless(held.IsSome, StorageReason.NotFound, subject),
            Matching { Revision: var revision } => Fault.Unless(
                held == Some(revision),
                held.IsSome ? StorageReason.Conflict : StorageReason.NotFound,
                (Subject: subject, Revision: revision)),
            AtVersion => Fault.Of(StorageReason.Unsupported, (Subject: subject, When: this)),
        };

    public Fin<Unit> MetVersion<TSubject>(Option<long> held, TSubject subject)
        => this switch {
            Absent => Fault.Unless(held.IsNone, StorageReason.Taken, subject),
            Exists => Fault.Unless(held.IsSome, StorageReason.NotFound, subject),
            AtVersion { Version: var version } => Fault.Unless(
                held.IfNone(0L) == version,
                StorageReason.Conflict,
                (Subject: subject, When: this, Held: held)),
            Matching => Fault.Of(StorageReason.Unsupported, (Subject: subject, When: this)),
        };

    internal static Fin<Unit> Revisioned(Option<Precondition> when)
        => Fault.Unless(!when.Exists(static condition => condition is AtVersion), StorageReason.Unsupported, when);

    internal static Fin<Unit> Appending(Option<Precondition> when)
        => when.Match<Fin<Unit>>(
            Some: static condition => condition switch {
                Absent or Exists or AtVersion { Version: >= 0 } => unit,
                AtVersion => Fault.Of(StorageReason.Invalid, condition),
                Matching => Fault.Of(StorageReason.Unsupported, condition),
            },
            None: static () => unit);

    internal static Operation<TResult> Change<T, TResult>(Option<Precondition> when, Func<Fin<T>> prepare, Func<StoreInterpreter, T, Fin<Execution<TResult>>> apply,
        bool document = false)
        => new(
            when.IsNone ? Replay.Idempotent : Replay.Atomic,
            () => {
                Lazy<Fin<T>> prepared = new(() => Revisioned(when).Bind(_ => prepare()));
                return (target, scope, _) => (Scope.Writable(scope), MatchingAllowed(target, scope, when, document))
                    .Apply(static (_, _) => unit)
                    .As()
                    .Bind(_ => prepared.Value)
                    .Bind(value => apply(target, value));
            });

    internal static Fin<Unit> MatchingAllowed(StoreInterpreter target, Option<Scope> scope, Option<Precondition> when, bool document = false)
        => Fault.Unless(
            !scope.Exists(static held => held is Scope.Batch) || !when.Exists(static held => held is Matching)
                || target.Capabilities.HasFlag(StoreCapabilities.BatchMatching) || (document && target.Capabilities.HasFlag(StoreCapabilities.DocumentBatchMatching)),
            StorageReason.Unsupported,
            (Engine: target.GetType(), Scope: scope, When: when));

    internal static Operation<bool> Delete(Option<Precondition> when, Func<StoreInterpreter, Fin<Execution<bool>>> delete, bool document = false)
        => new(
            when.IsNone ? Replay.Idempotent : Replay.Atomic,
            (target, scope, _) => (Scope.Writable(scope), MatchingAllowed(target, scope, when, document), Deleting(when))
                .Apply(static (_, _, _) => unit)
                .As()
                .Bind(_ => delete(target)));

    internal static Fin<Unit> Deleting(Option<Precondition> when)
        => Fault.Unless(!when.Exists(static condition => condition is Absent), StorageReason.Invalid, when).Bind(_ => Revisioned(when));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record WriteOutcome<T>(T Value) {
    public sealed record Created(T Value) : WriteOutcome<T>(Value);

    public sealed record Deduplicated(T Value) : WriteOutcome<T>(Value);
}
