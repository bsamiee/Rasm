using System.Globalization;

namespace Rasm.Telemetry.Api;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IFaultReason {
    public string Message { get; }
}

// --- [ERRORS] --------------------------------------------------------------------------

public sealed record Fault<TReason>(object? Subject, Option<TReason> Reason, Option<int> Index = default, Option<Error> Inner = default)
    : Expected("", 0, Inner),
    IValidationError<Fault<TReason>>
    where TReason : IFaultReason {
    public override string Message
        => string.Join(' ', Seq(
            Optional(Subject).Map(static held => held is "" ? "\"\"" : string.Create(CultureInfo.InvariantCulture, $"{held}")),
            Reason.Map(static reason => reason.Message),
            Index.Map(static at => string.Create(CultureInfo.InvariantCulture, $"at index {at}"))).Somes());

    public static Fault<TReason> Create(string message) => new(message, None);
}

public static class Fault {
    public static Fault<TReason> Of<TReason>(TReason reason, object? subject, Option<int> index = default, Option<Error> inner = default) where TReason : IFaultReason
        => new(subject, reason, index, inner);

    public static Fin<Unit> Unless<TReason, TSubject>(bool condition, TReason reason, TSubject subject, Option<int> index = default, Option<Error> inner = default)
        where TReason : IFaultReason => condition ? unit : Of(reason, subject, index, inner);

    public static Fault<TReason>? Rejection<TReason, T>(Fin<T> result, TReason reason) where TReason : IFaultReason
        => result.Match<Fault<TReason>?>(Succ: static _ => null, Fail: error => Rejected(error, reason, typeof(T)));

    public static (Fault<TReason>? Rejection, T? Item) Validate<TReason, T>(string? value, Func<string, Fin<T>> read, TReason reason) where TReason : IFaultReason where T : class
        => value is null ? default : read(value).Match<(Fault<TReason>?, T?)>(
            Succ: static item => (null, item),
            Fail: error => (Rejected(error, reason, typeof(T)), null));

    private static Fault<TReason> Rejected<TReason>(Error error, TReason reason, Type subject) where TReason : IFaultReason
        => error is { Count: 1, Head: Fault<TReason> fault } ? fault : Of(reason, subject, inner: error);
}
