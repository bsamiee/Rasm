using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SkippedFinalizerTests : CSharpAnalyzerVerifier<SkippedFinalizerAnalyzer> {
    [Fact]
    public Task FindsAnEvaluatedFailureReachingCleanupAndPreservesDeferredOperations() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Threading;
        using LanguageExt;
        using LanguageExt.Common;

        internal static class Ownership {
            internal static IO<int> Canceled(IO<int> read, CancellationToken token, IDisposable owned) =>
                (token.IsCancellationRequested ? IO.fail<int>(Errors.Cancelled) : IO.liftVAsync(() => read.RunAsync(token))).{|#0:Finally(IO.lift(owned.Dispose))|};

            internal static IO<int> Forwarded(Error failure, IO<Unit> close) {
                IO<int> stopped = IO.fail<int>(failure);
                return stopped.Map(static value => value * 2).{|#1:Finally(close)|};
            }

            internal static IO<int> Successive(Error failure, IO<Unit> first, IO<Unit> second) =>
                IO.fail<int>(failure).{|#5:Finally(first)|}.{|#6:Finally(second)|};

            internal static IO<int> Rejected(Error failure, IO<Unit> close) {
                Fin<int> result = Fin.Fail<int>(failure);
                return IO.lift(result).Local().{|#2:Finally(close)|};
            }

            internal static IO<int> Converted(Error failure, IO<Unit> close) =>
                IO.lift((Fin<int>)failure).{|#3:Finally(close)|};

            internal static IO<int> Left(Error failure, IO<Unit> close) =>
                IO.lift<int>(new Either<Error, int>.Left(failure)).{|#4:Finally(close)|};

            internal static IO<int> Superseded(Error failure, IO<Unit> close) {
                IO<int> stopped = IO.fail<int>(failure);
                stopped = IO.pure(1);
                return stopped.Finally(close);
            }

            internal static IO<int> Deferred(IO<int> read, CancellationToken token, IDisposable owned) =>
                IO.liftVAsync(() => read.RunAsync(token)).Finally(IO.lift(owned.Dispose));
            internal static IO<int> Masked(Error failure, IO<Unit> close) => IO.fail<int>(failure).Uninterruptible().Finally(close);
            internal static IO<int> Supplied(IO<int> read, IO<Unit> close) => read.Finally(close);
            internal static IO<int> DeferredFin(Error failure, IO<Unit> close) => IO.lift(() => Fin.Fail<int>(failure)).Finally(close);
            internal static IO<int> Unreachable(Error failure, IO<Unit> close) => (true ? IO.pure(1) : IO.fail<int>(failure)).Finally(close);
            internal static IO<int> UnreachableLift(Error failure, IO<Unit> close) => IO.lift(true ? Fin.Succ(1) : Fin.Fail<int>(failure)).Finally(close);
        }
        """,
        Diagnostic().WithLocation(0),
        Diagnostic().WithLocation(1),
        Diagnostic().WithLocation(2),
        Diagnostic().WithLocation(3),
        Diagnostic().WithLocation(4),
        Diagnostic().WithLocation(5),
        Diagnostic().WithLocation(6));
}
