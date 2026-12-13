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

    public override string Message =>
        string.Join(' ', [
            .. Optional(Subject).Map(static held => held is "" ? "\"\"" : string.Create(CultureInfo.InvariantCulture, $"{held}")).ToSeq(),
            .. Reason.Map(static reason => reason.Message).ToSeq(),
            .. Index.Map(static at => string.Create(CultureInfo.InvariantCulture, $"at index {at}")).ToSeq(),
        ]);

    static Fault<TReason> IValidationError<Fault<TReason>>.Create(string message) => new(message, None);
}

public static class Fault {
    public static Fault<TReason> Of<TReason>(TReason reason, object? subject, Option<int> index = default, Option<Error> inner = default) where TReason : IFaultReason =>
        new(subject, reason, index, inner);

    public static Fin<Unit> Unless<TReason>(bool flag, TReason reason, object? subject, Option<int> index = default) where TReason : IFaultReason =>
        flag ? unit : Of(reason, subject, index);

    internal static Fault<TReason>? Rejection<TReason, T>(Fin<T> result, TReason reason) where TReason : IFaultReason =>
        result.Match<Fault<TReason>?>(Succ: static _ => null, Fail: error =>
            error.Filter<Fault<TReason>>().Head is Fault<TReason> failure && error.Count is 1 ? failure : Of(reason, typeof(T), inner: error));

    internal static Fault<TReason>? Validate<TReason, T>(string? value, Func<string, Fin<T>> read, TReason reason, out T? item) where TReason : IFaultReason where T : class {
        Fin<Option<T>> parsed = Optional(value).Traverse(read).As();
        item = parsed.ToOption().Bind(static held => held).ValueUnsafe();
        return Rejection(parsed, reason);
    }
}
