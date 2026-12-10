using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Expect {
    public static Fault<TReason> FailedReason<TReason, T>(Fin<T> result, TReason expected) where TReason : IFaultReason =>
        Expect<Fault<TReason>>.FailedAll(result)
            .Find(fault => fault.Reason.Exists(reason => Equals(reason, expected)))
            .IfNone(() => throw FailException.ForFailure($"expected {typeof(TReason).Name}.{expected}, the result gave {result}"));

    public static async Task<Fault<TReason>> FailReasonAsync<TReason, T>(IO<T> effect, TReason expected) where TReason : IFaultReason =>
        FailedReason(await RunSafeAsync(effect).ConfigureAwait(false), expected);

    internal static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) =>
        IO.liftVAsync(_ => effect.RunAsync(TestContext.Current.CancellationToken)).RunSafeAsync().AsTask();

    internal static Seq<Error> Leaves(Error error) =>
        toSeq(LanguageExt.List.unfold(Seq(error), static pending => pending.Head.Map(current => current switch {
            ManyErrors many => (Option<Error>.None, many.Errors + pending.Tail),
            var leaf => (Some(leaf), pending.Tail),
        }))).Choose(static leaf => leaf).Strict();
}

public static class Expect<TError> where TError : Error {
    public static async Task<TError> FailAsync<T>(IO<T> effect) => Failed(await Expect.RunSafeAsync(effect).ConfigureAwait(false));

    public static async Task<Seq<TError>> FailAllAsync<T>(IO<T> effect) => FailedAll(await Expect.RunSafeAsync(effect).ConfigureAwait(false));

    public static TError Failed<T>(Fin<T> result) =>
        FailedAll(result) switch {
            [var single] => single,
            var matches => throw FailException.ForFailure($"expected one {typeof(TError).Name}, got {matches.Count} in {result}"),
        };

    public static Seq<TError> FailedAll<T>(Fin<T> result) =>
        result switch {
            Fin<T>.Fail { Error: var error } when Expect.Leaves(error).Choose(static leaf => leaf.IsType<TError>() && leaf.Filter<TError>().Head is TError matched ? Some(matched) : None).Strict() is { IsEmpty: false } matches => matches,
            var other => throw FailException.ForFailure($"expected {typeof(TError).Name}, the result gave {other}"),
        };
}
