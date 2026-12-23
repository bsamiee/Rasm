using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Expect {

    // --- [FAILURES]

    public static Fault<TReason> FailedReason<TReason, T>(Fin<T> result, TReason expected) where TReason : IFaultReason
        => (result is Fin<T>.Fail { Error: var failure }
                ? FailureLeaves<Fault<TReason>>(failure, fault => fault.Reason == Some(expected)).FirstOrDefault()
                : null)
            ?? throw FailException.ForFailure($"expected {typeof(TReason).Name}.{expected}, the result gave {result}");

    public static Fault<TReason> FailedReason<TReason>(bool created, Fault<TReason>? fault, TReason expected) where TReason : IFaultReason
        => !created && fault is { } refused && refused.Reason == Some(expected)
            ? refused
            : throw FailException.ForFailure($"expected {typeof(TReason).Name}.{expected}, creation gave {created} with {fault}");

    public static async Task<Fault<TReason>> FailReasonAsync<TReason, T>(IO<T> effect, TReason expected) where TReason : IFaultReason
        => FailedReason(await RunSafeAsync(effect).ConfigureAwait(false), expected);

    public static async Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) {
        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        return await effect.RunSafeAsync(scope).ConfigureAwait(false);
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
            => FailureLeaves<TError>(failure).Strict() is { IsEmpty: false } matches
                ? matches : throw FailException.ForFailure($"expected {typeof(TError).Name}, the failure gave {failure}");
    }

    private static Seq<TError> FailureLeaves<TError>(Error failure, Func<TError, bool>? accepts = null) where TError : Error {
        bool Matches(TError candidate) => !candidate.IsEmpty && (accepts?.Invoke(candidate) ?? true);

        Seq<TError> direct = failure.FoldM(error => error is TError matched && Matches(matched) ? Seq(matched) : Seq<TError>()).As();
        return direct.IsEmpty ? toSeq(failure.CausalChain().OfType<TError>().Where(Matches)) : direct;
    }

    // --- [CLOSENESS]

    public static void Close<T>(T expected, T actual, double tolerance, Func<T, T, double> distance, [CallerArgumentExpression(nameof(actual))] string context = "") {
        RequireTolerance(tolerance);
        double error = distance(expected, actual);
        _ = error >= 0d && error <= tolerance ? unit : throw FailException.ForFailure(
            string.Create(CultureInfo.InvariantCulture, $"{context} expected {expected}, got {actual}, distance {error}, tolerance {tolerance}"));
    }

    public static void Close(Complex expected, Complex actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Close(expected, actual, tolerance, static (left, right) => Complex.Abs(left - right), context);

    public static void Close(Vector2 expected, Vector2 actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Close(expected, actual, tolerance, static (left, right) => double.Hypot((double)left.X - right.X, (double)left.Y - right.Y), context);

    public static void Close(Vector3 expected, Vector3 actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Close(expected, actual, tolerance, static (left, right) =>
            double.Hypot(double.Hypot((double)left.X - right.X, (double)left.Y - right.Y), (double)left.Z - right.Z), context);

    public static void Close(Vector4 expected, Vector4 actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Close(expected, actual, tolerance, static (left, right) =>
            double.Hypot(double.Hypot((double)left.X - right.X, (double)left.Y - right.Y), double.Hypot((double)left.Z - right.Z, (double)left.W - right.W)), context);

    public static void Close(ReadOnlySpan<Vector4> expected, ReadOnlySpan<Vector4> actual, float tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => CloseChannels(MemoryMarshal.Cast<Vector4, float>(expected), MemoryMarshal.Cast<Vector4, float>(actual), tolerance, PixelSamples.Channels, context);

    public static void Close(ReadOnlySpan<float> expected, ReadOnlySpan<float> actual, float tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => CloseChannels(expected, actual, tolerance, 1, context);

    private static void CloseChannels(ReadOnlySpan<float> expected, ReadOnlySpan<float> actual, float tolerance, int channels, string context) {
        RequireTolerance(tolerance);
        int index = expected.Length == actual.Length
            ? expected.CommonPrefixLength(actual, EqualityComparer<float>.Create((left, right) => WithinTolerance(left, right, tolerance)))
            : throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"{context} expected {expected.Length / channels} elements, got {actual.Length / channels}"));
        _ = index == expected.Length ? unit : throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture,
            $"{context}[{index / channels}]{(channels is 1 ? "" : $"[{index % channels}]")} expected {expected[index]}, got {actual[index]}, tolerance {tolerance}"));
    }

    private static bool WithinTolerance(float left, float right, double tolerance) {
        double distance = double.Abs((double)left - right);
        (double smaller, double larger) = left < right ? (left, right) : (right, left);
        return distance < tolerance || (distance.CompareTo(tolerance) is 0 && larger - tolerance <= smaller && smaller + tolerance >= larger);
    }

    private static void RequireTolerance<T>(T tolerance) where T : IFloatingPointIeee754<T> {
        if (!T.IsFinite(tolerance) || tolerance < T.Zero)
            throw new ArgumentOutOfRangeException(nameof(tolerance), tolerance, "Expected a finite nonnegative tolerance.");
    }
}
