using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing;

public static class Expect {
    public static Fault<TReason> FailedReason<TReason, T>(Fin<T> result, TReason expected) where TReason : IFaultReason
        => result.RequireFailure().Failures<Fault<TReason>>()
            .Find(fault => fault.Reason.Exists(reason => Equals(reason, expected)))
            .IfNone(() => throw FailException.ForFailure($"expected {typeof(TReason).Name}.{expected}, the result gave {result}"));

    public static async Task<Fault<TReason>> FailReasonAsync<TReason, T>(IO<T> effect, TReason expected) where TReason : IFaultReason
        => FailedReason(await RunSafeAsync(effect).ConfigureAwait(false), expected);

    public static async Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) {
        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        return await effect.RunSafeAsync(scope).ConfigureAwait(false);
    }

    public static void Close<T>(T expected, T actual, double tolerance, Func<T, T, double> distance, [CallerArgumentExpression(nameof(actual))] string context = "") {
        double error = distance(expected, actual);
        Assert.True(double.IsFinite(tolerance) && error >= 0d && error <= tolerance,
            string.Create(CultureInfo.InvariantCulture, $"{context} expected {expected}, got {actual}, distance {error}, tolerance {tolerance}"));
    }

    public static void Close(ReadOnlySpan<Vector4> expected, ReadOnlySpan<Vector4> actual, float tolerance)
        => Close(MemoryMarshal.Cast<Vector4, float>(expected), MemoryMarshal.Cast<Vector4, float>(actual), tolerance);

    public static void Close(ReadOnlySpan<float> expected, ReadOnlySpan<float> actual, float tolerance) {
        ArgumentOutOfRangeException.ThrowIfNegative(tolerance);
        ArgumentOutOfRangeException.ThrowIfNotEqual(float.IsFinite(tolerance), other: true, nameof(tolerance));
        Assert.Equal<float>(expected.ToArray(), actual.ToArray(), (left, right) => float.Abs(left - right) <= tolerance);
    }

    extension<T>(Fin<T> result) {
        public Error RequireFailure() => result is Fin<T>.Fail { Error: var failure } ? failure : throw FailException.ForFailure($"expected a failure, the result gave {result}");
    }

    extension<T>(IO<T> effect) {
        public async Task<Error> RequireFailureAsync() => (await RunSafeAsync(effect).ConfigureAwait(false)).RequireFailure();
    }

    extension(Error failure) {
        public TError Single<TError>() where TError : Error
            => failure.Failures<TError>() switch {
                [var single] => single,
                var matches => throw FailException.ForFailure($"expected one {typeof(TError).Name}, got {matches.Count} in {failure}"),
            };

        public Seq<TError> Failures<TError>() where TError : Error
            => failure.FoldM(static leaf => leaf.Filter<TError>() is TError { IsEmpty: false } matched ? Seq(matched) : []).As().Strict() is { IsEmpty: false } matches
                ? matches : throw FailException.ForFailure($"expected {typeof(TError).Name}, the failure gave {failure}");
    }
}
