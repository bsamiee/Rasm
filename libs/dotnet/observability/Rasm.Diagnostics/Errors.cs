using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;

namespace Rasm.Diagnostics;

// --- [TYPES] ---------------------------------------------------------------------------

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
    Type IFault.ReasonType => Reason.Match(static reason => reason.GetType(), typeof(TReason));

    Option<IFaultReason> IFault.Reason => Reason.Map<IFaultReason>(static reason => reason);

    public override string Message
        => Subject is string text && Reason.IsNone && Index.IsNone
            ? text
            : string.Join(' ', Seq(
                Optional(Subject).Map(Written),
                Reason.Map(static reason => reason.Message),
                Index.Map(static index => string.Create(CultureInfo.InvariantCulture, $"at index {index}"))).Somes());

    private static string Written(object? value) => value switch {
        "" => "\"\"",
        ITuple parts => $"({string.Join(", ", Enumerable.Range(0, parts.Length).Select(at => Written(parts[at])))})",
        _ => string.Create(CultureInfo.InvariantCulture, $"{value}"),
    };

    public override string ToString() => Message;

    public bool HasReason(TReason reason) => Reason.Exists(held => EqualityComparer<TReason>.Default.Equals(held, reason));

    public Option<TSubject> SubjectAs<TSubject>() => Subject is TSubject typed ? Some(typed) : None;

    public Fault<TReason> At(int index) => this with { Index = index };

    public Fault<TReason> WithInner(Option<Error> inner) => new(Subject, Reason, Index, inner);

    public Fault<TMapped> MapReason<TMapped>(Func<TReason, TMapped> map) where TMapped : IFaultReason
        => new(Subject, Reason.Map(map), Index, Inner);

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

    public static Fin<T> Ensure<TReason, T>(T value, Func<T, bool> predicate, TReason reason, Option<int> index = default) where TReason : IFaultReason
        => predicate(value) ? value : Of(reason, value, index);

    public static Fault<TReason> Wrap<TReason, TSubject>(Error error, TReason reason, TSubject subject, Option<int> index = default) where TReason : IFaultReason
        => error is { Count: 1, Head: Fault<TReason> { Reason.IsSome: true } fault } ? fault : Of(reason, subject, index, error);

    public static Error Contextualize<TReason, TSubject>(Error error, TReason reason, TSubject subject, Option<int> index = default) where TReason : IFaultReason
        => error.IsCancellation ? error : Of(reason, subject, index, error);

    public static Fault<TReason>? Rejection<TReason, T>(Fin<T> result, TReason reason) where TReason : IFaultReason
        => result is Fin<T>.Fail { Error: var error } ? Wrap(error, reason, typeof(T)) : null;

    public static (Fault<TReason>? Rejection, T? Item) Validate<TReason, T>(string? value, Func<string, Fin<T>> read, TReason reason) where TReason : IFaultReason where T : class
        => value is null ? default : read(value).Match<(Fault<TReason>?, T?)>(
            Succ: static item => (null, item),
            Fail: error => (Wrap(error, reason, value), null));

    extension(Error error) {
        public Seq<Fault<TReason>> Faults<TReason>() where TReason : IFaultReason
            => toSeq(error.CausalChain().OfType<Fault<TReason>>());

        public IEnumerable<TResult> SelectReasons<TReason, TResult>(Func<IFault, TReason, TResult> project) where TReason : IFaultReason
            => error.CausalChain().OfType<IFault>().SelectMany(static fault => fault.Reason.AsEnumerable().OfType<TReason>(), project);

        public Seq<TReason> Reasons<TReason>() where TReason : IFaultReason
            => toSeq(error.SelectReasons<TReason, TReason>(static (_, reason) => reason));

        public Option<Fault<TReason>> FindFault<TReason>(TReason reason) where TReason : IFaultReason
            => error.Faults<TReason>().Find(fault => fault.HasReason(reason));

        public bool HasReason<TReason>(TReason reason) where TReason : IFaultReason
            => error.HasReason<TReason>(held => EqualityComparer<TReason>.Default.Equals(held, reason));

        public bool HasReason<TReason>(Func<TReason, bool> predicate) where TReason : IFaultReason
            => error.SelectReasons<TReason, bool>((_, reason) => predicate(reason)).Any(static matches => matches);
    }
}
