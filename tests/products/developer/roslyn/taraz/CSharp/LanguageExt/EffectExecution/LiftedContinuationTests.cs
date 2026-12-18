using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class LiftedContinuationTests : CodeFixVerifier<LiftedContinuationRule, CSharpCodeFix, CSharpCodeFixTest<LiftedContinuationRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task MappingAPureContinuationPreservesItsResultTypeAndDefersSideEffects() {
        const string Effects = """
            internal static IO<int> Getter(IO<System.Lazy<int>> source) => source.Bind(static cell => IO.lift(() => cell.Value));
            internal static IO<int> Overflow(IO<int> source) => source.Bind(static value => IO.lift(() => checked(value * 2)));
            internal static IO<decimal> Decimal(IO<decimal> source) => source.Bind(static value => IO.lift(() => value * 2m));
            internal static IO<int> Called(IO<string> source) => source.Bind(static text => IO.lift(() => Measure(text)));
            internal static IO<int> Stored(IO<int> source) => source.Bind(static value => IO.lift(() => last = value));
            internal static IO<int> Stepped(IO<int> source) => source.Bind(static _ => IO.lift(() => ++last));

            private static int Measure(string text) => text.Length;
        """;
        return VerifyCodeFixAsync(
            $$"""
            using LanguageExt;

            internal static class Continued {
                private static int last;

                internal static IO<int> Lifted(IO<int> source) => source.{|TRZ1011:Bind(static value => IO.lift(() => value * 2))|};
                internal static IO<long> Widened(IO<int> source) => source.{|TRZ1011:Bind(static value => IO.pure<long>(value))|};
                internal static IO<int> Same(IO<int> source) => source.{|TRZ1011:Bind(static value => IO.pure(value))|};
                internal static IO<int> Replaced(IO<int> source, int other) => source.{|TRZ1011:Bind(_ => IO.pure(other))|};
                internal static IO<int> Twice(IO<int> source) => source.{|TRZ1011:Bind(static first => IO.pure(first + 1))|}.{|TRZ1011:Bind(static second => IO.pure(second * 2))|};
            {{Effects}}
            }
            """,
            $$"""
            using LanguageExt;

            internal static class Continued {
                private static int last;

                internal static IO<int> Lifted(IO<int> source) => source.Map(static value => value * 2);
                internal static IO<long> Widened(IO<int> source) => source.Map<long>(static value => value);
                internal static IO<int> Same(IO<int> source) => source;
                internal static IO<int> Replaced(IO<int> source, int other) => source.Map(_ => other);
                internal static IO<int> Twice(IO<int> source) => source.Map(static first => first + 1).Map(static second => second * 2);
            {{Effects}}
            }
            """);
    }

    [Fact]
    public Task ReportsWithoutAFixAContinuationHoldingACommentOutsideItsOperands()
        => new CSharpCodeFixTest<LiftedContinuationRule, CSharpCodeFix> {
            TestCode = """
        using LanguageExt;

        internal static class Continued {
            internal static IO<int> Commented(IO<int> source) => source.{|TRZ1011:Bind(value => /* next */ IO.pure(value + 1 /* one */))|};
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task RewritesCallFreeLaterFromClauseToLetAndKeepsFromClausesWithEffects() {
        const string Effects = """
            internal static IO<int> Measured(IO<string> source) =>
                from text in source
                from length in IO.lift(() => Measure(text))
                select length;

            internal static IO<int> Started =>
                from value in IO.pure(1)
                from next in Next(value)
                select next;

            private static int Measure(string text) => text.Length;

            private static IO<int> Next(int value) => IO.lift(() => Measure($"{value}"));
        """;
        return VerifyCodeFixAsync(
            $$"""
            using LanguageExt;

            internal static class Queried {
                internal static IO<int> Pure(IO<int> source) =>
                    from value in source
                    from next in {|TRZ1011:IO.pure(value + 1)|}
                    select next;

            {{Effects}}
            }
            """,
            $$"""
            using LanguageExt;

            internal static class Queried {
                internal static IO<int> Pure(IO<int> source) =>
                    from value in source
                    let next = value + 1
                    select next;

            {{Effects}}
            }
            """);
    }

    [Fact]
    public Task LiftsStableResultsInsideContinuationsAndPreservesDeferredFailureAndReads() {
        const string Deferred = """
            internal static IO<int> Deferred(Fin<int> result, IO<Unit> close) => IO.lift(() => result).Finally(close);
            internal static IO<int> Named(IO<Fin<int>> source) => source.Bind(static parsed => IO.lift<int>(f: () => parsed));

            internal static IO<int> Changed(Fin<int> result) {
                IO<int> read = IO.pure(0).Bind(_ => IO.lift(() => result));
                result = 1;
                return read;
            }

        """;
        return VerifyCodeFixAsync(
            $$"""
            using LanguageExt;
            using LanguageExt.Common;

            internal static class Evaluated {
                internal static IO<int> Rebound(IO<Fin<int>> source) => source.Bind(static parsed => {|TRZ1011:IO.lift(() => parsed)|});
                internal static IO<int> Nested(IO<Either<Error, int>> source) =>
                    from encoded in source
                    from value in {|TRZ1011:IO.lift(() => encoded)|}
                    select value + 1;
            {{Deferred}}
            }
            """,
            $$"""
            using LanguageExt;
            using LanguageExt.Common;

            internal static class Evaluated {
                internal static IO<int> Rebound(IO<Fin<int>> source) => source.Bind(static parsed => IO.lift(parsed));
                internal static IO<int> Nested(IO<Either<Error, int>> source) =>
                    from encoded in source
                    from value in IO.lift(encoded)
                    select value + 1;
            {{Deferred}}
            }
            """);
    }
}
