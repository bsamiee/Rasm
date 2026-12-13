using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Expect {
    public static Fault<TReason> FailedReason<TReason, T>(Fin<T> result, TReason expected) where TReason : IFaultReason =>
        result.RequireFailure().Failures<Fault<TReason>>()
            .Find(fault => fault.Reason.Exists(reason => Equals(reason, expected)))
            .IfNone(() => throw FailException.ForFailure($"expected {typeof(TReason).Name}.{expected}, the result gave {result}"));

    public static async Task<Fault<TReason>> FailReasonAsync<TReason, T>(IO<T> effect, TReason expected) where TReason : IFaultReason =>
        FailedReason(await RunSafeAsync(effect).ConfigureAwait(false), expected);

    private static ValueTask<Fin<T>> RunSafeAsync<T>(IO<T> effect) =>
        IO.liftVAsync(_ => effect.RunAsync(TestContext.Current.CancellationToken)).RunSafeAsync();

    extension<T>(Fin<T> result) {
        public Error RequireFailure() =>
            result switch {
                Fin<T>.Fail { Error: var failure } => failure,
                var success => throw FailException.ForFailure($"expected a failure, the result gave {success}"),
            };
    }

    extension<T>(IO<T> effect) {
        public async Task<Error> RequireFailureAsync() =>
            (await RunSafeAsync(effect).ConfigureAwait(false)).RequireFailure();
    }

    extension(Error failure) {
        public TError Single<TError>() where TError : Error =>
            failure.Failures<TError>() switch {
                [var single] => single,
                var matches => throw FailException.ForFailure($"expected one {typeof(TError).Name}, got {matches.Count} in {failure}"),
            };

        public Seq<TError> Failures<TError>() where TError : Error =>
            failure.FoldM<Seq, TError>(static leaf => leaf.Filter<TError>() is TError { IsEmpty: false } matched ? Seq(matched) : []).As().Strict() switch {
                { IsEmpty: false } matches => matches,
                _ => throw FailException.ForFailure($"expected {typeof(TError).Name}, the failure gave {failure}"),
            };
    }
}
