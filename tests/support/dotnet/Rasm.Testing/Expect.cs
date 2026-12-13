using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Expect {
    public static Fault<TReason> FailedReason<TReason, T>(Fin<T> result, TReason expected) where TReason : IFaultReason =>
        result.FailedAll<Fault<TReason>>()
            .Find(fault => fault.Reason.Exists(reason => Equals(reason, expected)))
            .IfNone(() => throw FailException.ForFailure($"expected {typeof(TReason).Name}.{expected}, the result gave {result}"));

    public static async Task<Fault<TReason>> FailReasonAsync<TReason, T>(IO<T> effect, TReason expected) where TReason : IFaultReason =>
        FailedReason(await RunSafeAsync(effect).ConfigureAwait(false), expected);

    private static ValueTask<Fin<T>> RunSafeAsync<T>(IO<T> effect) =>
        IO.liftVAsync(_ => effect.RunAsync(TestContext.Current.CancellationToken)).RunSafeAsync();

    extension<T>(Fin<T> result) {
        public TError Failed<TError>() where TError : Error =>
            result.FailedAll<TError>() switch {
                [var single] => single,
                var matches => throw FailException.ForFailure($"expected one {typeof(TError).Name}, got {matches.Count} in {result}"),
            };

        public Seq<TError> FailedAll<TError>() where TError : Error =>
            result switch {
                Fin<T>.Fail { Error: var error } when error.FoldM<Seq, TError>(static leaf =>
                    leaf.Filter<TError>() is TError { IsEmpty: false } matched ? Seq(matched) : []).As().Strict() is { IsEmpty: false } matches => matches,
                var other => throw FailException.ForFailure($"expected {typeof(TError).Name}, the result gave {other}"),
            };
    }

    extension<T>(IO<T> effect) {
        public async Task<TError> FailAsync<TError>() where TError : Error =>
            (await RunSafeAsync(effect).ConfigureAwait(false)).Failed<TError>();

        public async Task<Seq<TError>> FailAllAsync<TError>() where TError : Error =>
            (await RunSafeAsync(effect).ConfigureAwait(false)).FailedAll<TError>();
    }
}
