using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatchPredicateTests : CSharpCodeFixVerifier<CatchPredicateRule> {
    [Fact]
    public Task RewritesPredicateCatchOverEvaluatedFailureToCatchOperator() => VerifyCodeFixAsync(
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static IO<int> Failed(Error failure) => {|#0:IO.fail<int>(failure).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Lifted(Fin<int> result) => {|#1:IO.lift(result).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Either(Either<Error, int> result) => {|#2:IO.lift(result).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Mapped(Fin<int> result) => {|#3:IO.lift(result).Map(static value => value + 1).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Branch(bool failed, Error failure) => {|#4:(failed ? IO.fail<int>(failure) : IO.pure(1)).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Switched(bool failed, Error failure) => {|#5:(failed switch { true => IO.fail<int>(failure), false => IO.pure(1) }).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Unknown(IO<int> supplied) => {|#6:supplied.Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> MethodGroup(IO<int> supplied, Func<Error, bool> predicate, Func<Error, K<IO, int>> recovery) => {|#7:supplied.Catch(predicate, recovery)|};
            internal static IO<int> Nested(Error failure) => {|#8:IO.fail<int>(failure).Catch(static _ => false, static error => {|#9:IO.fail<int>(error).Catch(static _ => false, static _ => IO.pure(0))|})|};
        }
        """,
        [
            Diagnostic().WithLocation(0),
            Diagnostic().WithLocation(1),
            Diagnostic().WithLocation(2),
            Diagnostic().WithLocation(3),
            Diagnostic().WithLocation(4),
            Diagnostic().WithLocation(5),
            Diagnostic().WithLocation(6),
            Diagnostic().WithLocation(7),
            Diagnostic().WithLocation(8),
            Diagnostic().WithLocation(9),
        ],
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static IO<int> Failed(Error failure) => IO.fail<int>(failure) | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Lifted(Fin<int> result) => IO.lift(result) | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Either(Either<Error, int> result) => IO.lift(result) | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Mapped(Fin<int> result) => IO.lift(result).Map(static value => value + 1) | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Branch(bool failed, Error failure) => (failed ? IO.fail<int>(failure) : IO.pure(1)) | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Switched(bool failed, Error failure) => (failed switch { true => IO.fail<int>(failure), false => IO.pure(1) }) | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Unknown(IO<int> supplied) => supplied | @catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> MethodGroup(IO<int> supplied, Func<Error, bool> predicate, Func<Error, K<IO, int>> recovery) => supplied | @catch(predicate, recovery);
            internal static IO<int> Nested(Error failure) => IO.fail<int>(failure) | @catch(static _ => false, static error => IO.fail<int>(error) | @catch(static _ => false, static _ => IO.pure(0)));
        }
        """);

    [Fact]
    public Task RewritesANamedCatchUnderTheRecoveryParameterNamesInWrittenOrder() => VerifyCodeFixAsync(
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static Func<Error, bool> Predicate() => static _ => false;
            internal static Func<Error, K<IO, int>> Recovery() => static _ => IO.pure(0);
            internal static IO<int> Named(Error failure) => {|#0:IO.fail<int>(failure).Catch(Fail: static _ => IO.pure(0), Predicate: static _ => false)|};
            internal static IO<int> EvaluatedArguments(Error failure) => {|#1:IO.fail<int>(failure).Catch(Fail: Recovery(), Predicate: Predicate())|};
        }
        """,
        [Diagnostic().WithLocation(0), Diagnostic().WithLocation(1)],
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static Func<Error, bool> Predicate() => static _ => false;
            internal static Func<Error, K<IO, int>> Recovery() => static _ => IO.pure(0);
            internal static IO<int> Named(Error failure) => IO.fail<int>(failure) | @catch(Fail: static _ => IO.pure(0), predicate: static _ => false);
            internal static IO<int> EvaluatedArguments(Error failure) => IO.fail<int>(failure) | @catch(Fail: Recovery(), predicate: Predicate());
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixACatchReadByAMemberAccess() => VerifyUnfixedAsync(
        """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class FailureChecks {
            internal static IO<int> Chained(Error failure) => {|#0:IO.fail<int>(failure).Catch(static _ => false, static _ => IO.pure(0))|}.Map(static value => value + 1);
        }
        """,
        Diagnostic().WithLocation(0));

    [Fact]
    public Task KeepsCatchWhenTheEffectHasNoEligibleFailureOrThePredicateAlwaysMatches() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;

        internal static class DeferredChecks {
            internal static IO<int> Pure() => IO.pure(1).Catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Lifted() => IO.lift(static () => 1).Catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Mapped() => IO.lift(static () => 1).Map(static value => value + 1).Catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Always(Error failure) => IO.fail<int>(failure).Catch(static _ => true, static _ => IO.pure(0));
            internal static IO<int> Local() {
                IO<int> supplied = IO.lift(static () => 1);
                return supplied.Catch(static _ => false, static _ => IO.pure(0));
            }
        }

        internal static class DeferredWrappers {
            internal static IO<int> Uninterruptible(Error failure) => IO.fail<int>(failure).Uninterruptible().Catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Timed(Error failure) => IO.fail<int>(failure).Timeout(TimeSpan.FromSeconds(1)).Catch(static _ => false, static _ => IO.pure(0));
            internal static IO<int> Converted(Error failure) {
                IO<int> supplied = failure;
                return supplied.Catch(static _ => false, static _ => IO.pure(0));
            }
            internal static IO<int> Recovered(Error failure) => IO.fail<int>(failure).Catch(static _ => true, static _ => IO.pure(0)).Catch(static _ => false, static _ => IO.pure(1));
        }
        """);

    [Fact]
    public Task RewritesCatchOnlyWhereFailureAssignmentReachesIt() {
        static string Source(string looped, string finalized) => $$"""
            using LanguageExt;
            using LanguageExt.Common;
            using LanguageExt.Traits;
            using static LanguageExt.Prelude;

            internal static class ReachingFailures {
                internal static IO<int> LaterWrite(Error failure) {
                    IO<int> supplied = IO.pure(1);
                    IO<int> first = supplied.Catch(static _ => false, static _ => IO.pure(0));
                    supplied = IO.fail<int>(failure);
                    return first;
                }
                internal static IO<int> Disjoint(Error failure, bool failed) {
                    IO<int> supplied = IO.pure(1);
                    if (failed) {
                        supplied = IO.fail<int>(failure);
                        return supplied;
                    }
                    return supplied.Catch(static _ => false, static _ => IO.pure(0));
                }
                internal static IO<int> Looped(Error failure, bool failed) {
                    IO<int> supplied = IO.pure(1);
                    while (failed) {
                        supplied = IO.fail<int>(failure);
                        failed = false;
                    }
                    return {{looped}};
                }
                internal static IO<int> FinallyPure(Error failure) {
                    IO<int> supplied = IO.pure(1);
                    try { supplied = IO.fail<int>(failure); }
                    finally { supplied = IO.pure(1); }
                    return supplied.Catch(static _ => false, static _ => IO.pure(0));
                }
                internal static IO<int> FinallyFailed(Error failure) {
                    IO<int> supplied = IO.pure(1);
                    try { supplied = IO.pure(1); }
                    finally { supplied = IO.fail<int>(failure); }
                    return {{finalized}};
                }
            }
            """;
        const string Caught = "supplied | @catch(static _ => false, static _ => IO.pure(0))";
        return VerifyCodeFixAsync(
            Source(
                looped: "{|#0:supplied.Catch(static _ => false, static _ => IO.pure(0))|}",
                finalized: "{|#1:supplied.Catch(static _ => false, static _ => IO.pure(0))|}"),
            [Diagnostic().WithLocation(0), Diagnostic().WithLocation(1)],
            Source(Caught, Caught));
    }
}
