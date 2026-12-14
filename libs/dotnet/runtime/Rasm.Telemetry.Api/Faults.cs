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
    public object? Subject { get; } = Subject;
    public Option<TReason> Reason { get; } = Reason;

    public override string Message
        => (Rendered(Subject), Reason.Map(static reason => reason.Message).ValueUnsafe(), Index.ToNullable()) switch {
            ( { } held, { } stated, { } at) => string.Create(CultureInfo.InvariantCulture, $"{held} {stated} at index {at}"),
            ( { } held, { } stated, null) => $"{held} {stated}",
            ( { } held, null, { } at) => string.Create(CultureInfo.InvariantCulture, $"{held} at index {at}"),
            (null, { } stated, { } at) => string.Create(CultureInfo.InvariantCulture, $"{stated} at index {at}"),
            (null, null, { } at) => string.Create(CultureInfo.InvariantCulture, $"at index {at}"),
            ( { } held, null, null) => held,
            (null, { } stated, null) => stated,
            (null, null, null) => "",
        };

    private static string? Rendered(object? subject)
        => subject switch {
            null => null,
            "" => "\"\"",
            string text => text,
            _ => string.Create(CultureInfo.InvariantCulture, $"{subject}"),
        };

    public static Fault<TReason> Create(string message) => new(message, None);
}

public static class Fault {
    public static Fault<TReason> Of<TReason>(TReason reason, object? subject, Option<int> index = default, Option<Error> inner = default) where TReason : IFaultReason
        => new(subject, reason, index, inner);

    private static readonly Fin<Unit> s_passed = unit;

    public static Fin<Unit> Unless<TReason, TSubject>(bool flag, TReason reason, TSubject subject, Option<int> index = default) where TReason : IFaultReason
        => flag ? s_passed : Of(reason, subject, index);

    public static Fin<Unit> Unless<TReason, TState>(bool flag, TReason reason, TState state, Func<TState, object?> subject, Option<int> index = default) where TReason : IFaultReason
        => flag ? s_passed : Of(reason, subject(state), index);

    internal static Fault<TReason>? Rejection<TReason, T>(Fin<T> result, TReason reason) where TReason : IFaultReason
        => result.Match<Fault<TReason>?>(Succ: static _ => null, Fail: error =>
            error.Filter<Fault<TReason>>().Head is Fault<TReason> failure && error.Count is 1 ? failure : Of(reason, typeof(T), inner: error));

    internal static Fault<TReason>? Validate<TReason, T>(string? value, Func<string, Fin<T>> read, TReason reason, out T? item) where TReason : IFaultReason where T : class {
        Fin<Option<T>> parsed = Optional(value).Traverse(read).As();
        item = parsed.ToOption().Bind(static held => held).ValueUnsafe();
        return Rejection(parsed, reason);
    }
}
