using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.ErrorIdentity;

public sealed class CatchPredicateTests : CodeFixVerifier<CatchPredicateRule, CSharpCodeFix, CSharpCodeFixTest<CatchPredicateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RecoveryStillTestsThePredicateWhenFailureIsAlreadyAvailable()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static IO<int> Failed(Error failure) => {|TRZ1013:IO.fail<int>(failure).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Lifted(Fin<int> result) => {|TRZ1013:IO.lift(result).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Either(Either<Error, int> result) => {|TRZ1013:IO.lift(result).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Mapped(Fin<int> result) => {|TRZ1013:IO.lift(result).Map(static value => value + 1).Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> Branch(bool failed, Error failure) => {|TRZ1013:(failed ? IO.fail<int>(failure) : IO.pure(1))
                .Catch(static _ => false, static _ => IO.pure(0))|};
            internal static IO<int> MethodGroup(IO<int> supplied, Func<Error, bool> predicate, Func<Error, K<IO, int>> recovery) => {|TRZ1013:supplied.Catch(predicate, recovery)|};
            internal static IO<int> Nested(Error failure)
                => {|TRZ1013:IO.fail<int>(failure).Catch(static _ => false, static error => {|TRZ1013:IO.fail<int>(error).Catch(static _ => false, static _ => IO.pure(0))|})|};
        }
        """,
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
            internal static IO<int> MethodGroup(IO<int> supplied, Func<Error, bool> predicate, Func<Error, K<IO, int>> recovery) => supplied | @catch(predicate, recovery);
            internal static IO<int> Nested(Error failure)
                => IO.fail<int>(failure) | @catch(static _ => false, static error => IO.fail<int>(error) | @catch(static _ => false, static _ => IO.pure(0)));
        }
        """);

    [Fact]
    public Task RecoveryFactoriesStillRunInWrittenOrderAfterRenamingThePredicate()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static Func<Error, bool> Predicate() => static _ => false;
            internal static Func<Error, K<IO, int>> Recovery() => static _ => IO.pure(0);
            internal static IO<int> EvaluatedArguments(Error failure) => {|TRZ1013:IO.fail<int>(failure).Catch(Fail: Recovery(), Predicate: Predicate())|};
        }
        """,
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class FailureChecks {
            internal static Func<Error, bool> Predicate() => static _ => false;
            internal static Func<Error, K<IO, int>> Recovery() => static _ => IO.pure(0);
            internal static IO<int> EvaluatedArguments(Error failure) => IO.fail<int>(failure) | @catch(Fail: Recovery(), predicate: Predicate());
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixACatchReadByAMemberAccess()
        => new CSharpCodeFixTest<CatchPredicateRule, CSharpCodeFix> {
            TestCode = """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class FailureChecks {
            internal static IO<int> Chained(Error failure) => {|TRZ1013:IO.fail<int>(failure).Catch(static _ => false, static _ => IO.pure(0))|}.Map(static value => value + 1);
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task KeepsCatchWhenTheEffectHasNoEligibleFailureOrThePredicateAlwaysMatches()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;

        internal static class DeferredChecks {
            internal static System.Linq.Expressions.Expression<Func<IO<int>>> Quoted(Error error) =>
                () => IO.fail<int>(error).Catch(_ => false, _ => IO.pure(0));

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
            internal static IO<int> Recovered(Error failure)
                => IO.fail<int>(failure).Catch(static _ => true, static _ => IO.pure(0)).Catch(static _ => false, static _ => IO.pure(1));
        }
        """);

    [Fact]
    public Task RewritesCatchOnlyWhereFailureAssignmentReachesIt() {
        static string Source(string recovery)
            => $$"""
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
                    return {{recovery}};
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
                    return {{recovery}};
                }
            }
            """;
        return VerifyCodeFixAsync(
            Source("{|TRZ1013:supplied.Catch(static _ => false, static _ => IO.pure(0))|}"),
            Source("supplied | @catch(static _ => false, static _ => IO.pure(0))"));
    }
}
