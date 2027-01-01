using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LiftedContinuationTests : CSharpRuleTest<LiftedContinuationRule> {
    [Fact]
    public Task MappingAPureContinuationPreservesItsResultTypeAndDefersSideEffects()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using LanguageExt;

            internal static class Continued {
                private static int last;

                internal static IO<int> Lifted(IO<int> source) => source.{{edit("{|TNET0807:Bind(static value => IO.lift(() => value * 2))|}", "Map(static value => value * 2)")}};
                internal static IO<long> Widened(IO<int> source) => source.{{edit("{|TNET0807:Bind(static value => IO.pure<long>(value))|}", "Map<long>(static value => value)")}};
                internal static IO<int> Same(IO<int> source) => source{{edit(".{|TNET0807:Bind(static value => IO.pure(value))|}", "")}};
                internal static IO<int> Replaced(IO<int> source, int other) => source.{{edit("{|TNET0807:Bind(_ => IO.pure(other))|}", "Map(_ => other)")}};
                internal static IO<int> Twice(IO<int> source) => source.{{edit(
                    "{|TNET0807:Bind(static first => IO.pure(first + 1))|}.{|TNET0807:Bind(static second => IO.pure(second * 2))|}",
                    "Map(static first => first + 1).Map(static second => second * 2)")}};
                internal static IO<int> Getter(IO<System.Lazy<int>> source) => source.Bind(static cell => IO.lift(() => cell.Value));
                internal static IO<int> Overflow(IO<int> source) => source.Bind(static value => IO.lift(() => checked(value * 2)));
                internal static IO<decimal> Decimal(IO<decimal> source) => source.Bind(static value => IO.lift(() => value * 2m));
                internal static IO<int> Called(IO<string> source) => source.Bind(static text => IO.lift(() => Measure(text)));
                internal static IO<int> Stored(IO<int> source) => source.Bind(static value => IO.lift(() => last = value));
                internal static IO<int> Stepped(IO<int> source) => source.Bind(static _ => IO.lift(() => ++last));

                private static int Measure(string text) => text.Length;
            }
            """,
        });

    [Fact]
    public Task RewritesCallFreeLaterFromClauseToLetAndKeepsFromClausesWithEffects()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using LanguageExt;

            internal static class Queried {
                internal static IO<int> Pure(IO<int> source) =>
                    from value in source
                    {{edit("from next in {|TNET0807:IO.pure(value + 1)|}", "let next = value + 1")}}
                    select next;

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
            }
            """,
        });

    [Fact]
    public Task LiftsStableResultsInsideContinuationsAndPreservesDeferredFailureAndReads()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using LanguageExt;
            using LanguageExt.Common;

            internal static class Evaluated {
                internal static IO<int> Rebound(IO<Fin<int>> source) => source.Bind(static parsed => {{edit("{|TNET0807:IO.lift<int>(f: () => parsed)|}", "IO.lift<int>(ma: parsed)")}});
                internal static IO<int> Nested(IO<Either<Error, int>> source) =>
                    from encoded in source
                    from value in {{edit("{|TNET0807:IO.lift(() => encoded)|}", "IO.lift(encoded)")}}
                    select value + 1;
                internal static IO<int> Deferred(Fin<int> result, IO<Unit> close) => IO.lift(() => result).Finally(close);

                internal static IO<int> Changed(Fin<int> result) {
                    IO<int> read = IO.pure(0).Bind(_ => IO.lift(() => result));
                    result = 1;
                    return read;
                }
            }
            """,
        });
}
