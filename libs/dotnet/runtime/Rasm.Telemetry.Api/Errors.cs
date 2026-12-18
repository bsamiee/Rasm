using System.Collections.Generic;
using System.Globalization;
using LanguageExt.UnsafeValueAccess;
using Rasm.Telemetry;

namespace Rasm.Telemetry.Api;

// --- [MODELS] --------------------------------------------------------------------------

public interface IFaultReason {
    public string Message { get; }
}

public interface IFault {
    public Type ReasonType { get; }
    public object? Subject { get; }
    public Option<IFaultReason> Reason { get; }
    public Option<int> Index { get; }
}

public sealed record Fault<TReason>(object? Subject, Option<TReason> Reason, Option<int> Index = default, Option<Error> Inner = default)
    : Expected("", 0, Inner),
    IValidationError<Fault<TReason>>,
    IFault
    where TReason : IFaultReason {
    Type IFault.ReasonType => typeof(TReason);

    Option<IFaultReason> IFault.Reason => Reason.Map<IFaultReason>(static reason => reason);

    public override string Message
        => (Subject switch { null => null, "" => "\"\"", var subject => string.Create(CultureInfo.InvariantCulture, $"{subject}") },
            Reason.Map(static reason => reason.Message).ValueUnsafe(),
            Index.Map(static index => string.Create(CultureInfo.InvariantCulture, $"at index {index}")).ValueUnsafe()) switch {
            ({ } subject, { } reason, { } index) => $"{subject} {reason} {index}",
            ({ } subject, { } reason, null) => $"{subject} {reason}",
            ({ } subject, null, { } index) => $"{subject} {index}",
            (null, { } reason, { } index) => $"{reason} {index}",
            ({ } subject, null, null) => subject,
            (null, { } reason, null) => reason,
            (null, null, { } index) => index,
            (null, null, null) => "",
        };

    public bool HasReason(TReason reason) => Reason.Exists(held => EqualityComparer<TReason>.Default.Equals(held, reason));

    public Option<TSubject> SubjectAs<TSubject>() => Subject is TSubject typed ? Some(typed) : None;

    public Fault<TReason> At(int index) => this with { Index = index };

    public Fault<TReason> WithInner(Option<Error> inner) => new(Subject, Reason, Index, inner);

    public static Fault<TReason> Create(string message) => new(message, None);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fault {
    public static Fault<TReason> Of<TReason>(TReason reason, object? subject, Option<int> index = default, Option<Error> inner = default) where TReason : IFaultReason
        => new(subject, reason, index, inner);

    public static Fin<Unit> Unless<TReason, TSubject>(bool condition, TReason reason, TSubject subject, Option<int> index = default, Option<Error> inner = default)
        where TReason : IFaultReason => condition ? unit : Of(reason, subject, index, inner);

    public static Guard<Error, Unit> Guard<TReason, TSubject>(bool condition, TReason reason, Func<TSubject> subject, Option<int> index = default) where TReason : IFaultReason
        => guard<Error>(condition, () => Of(reason, subject(), index));

    public static Fin<T> Require<TReason, T>(Option<T> value, TReason reason, object? subject, Option<int> index = default) where TReason : IFaultReason
        => value.Match<Fin<T>>(Some: static held => held, None: () => Of(reason, subject, index));

    public static Fin<T> Ensure<TReason, T>(T value, Func<T, bool> predicate, TReason reason, Option<int> index = default) where TReason : IFaultReason
        => predicate(value) ? value : Of(reason, value, index);

    public static Fault<TReason> Wrap<TReason, TSubject>(Error error, TReason reason, TSubject subject, Option<int> index = default) where TReason : IFaultReason
        => error is { Count: 1, Head: Fault<TReason> fault } ? fault : Of(reason, subject, index, error);

    public static Error Contextualize<TReason, TSubject>(Error error, TReason reason, TSubject subject, Option<int> index = default) where TReason : IFaultReason
        => error.IsCancellation ? error : Of(reason, subject, index, error);

    public static Fault<TReason>? Rejection<TReason, T>(Fin<T> result, TReason reason) where TReason : IFaultReason
        => result.Match<Fault<TReason>?>(Succ: static _ => null, Fail: error => Wrap(error, reason, typeof(T)));

    public static (Fault<TReason>? Rejection, T? Item) Validate<TReason, T>(string? value, Func<string, Fin<T>> read, TReason reason) where TReason : IFaultReason where T : class
        => value is null ? default : read(value).Match<(Fault<TReason>?, T?)>(
            Succ: static item => (null, item),
            Fail: error => (Wrap(error, reason, typeof(T)), null));

    extension(Error error) {
        public Seq<Fault<TReason>> Faults<TReason>() where TReason : IFaultReason
            => toSeq(error.CausalChain().OfType<Fault<TReason>>()).Strict();

        public Seq<TReason> Reasons<TReason>() where TReason : IFaultReason
            => error.Faults<TReason>().Choose(static fault => fault.Reason).Strict();

        public Option<Fault<TReason>> FindFault<TReason>(TReason reason) where TReason : IFaultReason
            => error.Faults<TReason>().Find(fault => fault.HasReason(reason));

        public bool HasReason<TReason>(TReason reason) where TReason : IFaultReason
            => error.FindFault(reason).IsSome;

        public bool HasReason<TReason>(Func<TReason, bool> predicate) where TReason : IFaultReason
            => error.Reasons<TReason>().Exists(predicate);
    }
}
