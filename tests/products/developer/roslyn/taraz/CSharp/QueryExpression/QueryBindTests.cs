using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.QueryExpression;

public sealed class QueryBindTests : CodeFixVerifier<QueryBindRule, CSharpCodeFix, CSharpCodeFixTest<QueryBindRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task KeepsTheReceiverWithTheContinuationAndItsEnclosingScope()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;

        internal static class Steps {
            internal static IO<int> Read(IO<int> source, Func<int, IO<int>> body)
                => ({|TRZ3121:from item in source
                    from value in body(item)
                    select value|}).Bracket();

            internal static IO<int> Next(IO<int> source)
                => {|TRZ3121:from item in source
                   from value in IO.pure(item + 1)
                   select value|};
        }
        """,
            """
        using System;
        using LanguageExt;

        internal static class Steps {
            internal static IO<int> Read(IO<int> source, Func<int, IO<int>> body)
                => source.Bind(item => body(item)).Bracket();

            internal static IO<int> Next(IO<int> source)
                => source.Bind(static item => IO.pure(item + 1));
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixAQueryHoldingACommentOutsideItsOperands()
        => new CSharpCodeFixTest<QueryBindRule, CSharpCodeFix> {
            TestCode = """
        using LanguageExt;

        internal static class Steps {
            internal static IO<int> Then(IO<int> source, IO<int> next)
                => {|TRZ3121:from item in source
                   from value in /* deferred */ next
                   select value|};
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task PreservesAnUnderscoreReferencedByTheContinuation()
        => VerifyCodeFixAsync(
            """
        using System.Collections.Generic;
        using System.Linq;

        internal static class Values {
            private static readonly int[] _ = [8, 13];

            internal static IEnumerable<int> Expand(string[] source) =>
                {|TRZ3121:from item in source
                 from found in _
                 select found|};
        }
        """,
            """
        using System.Collections.Generic;
        using System.Linq;

        internal static class Values {
            private static readonly int[] _ = [8, 13];

            internal static IEnumerable<int> Expand(string[] source) =>
                source.SelectMany(static item => _);
        }
        """);

    [Fact]
    public Task BindingRequiresAnIdentityProjectionAndAKnownQueryProvider()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq;

        internal static class Projection {
            internal static string Captured(int[] values) =>
                Describe(from first in values from second in Pair(first) select second);

            private static string Describe(System.Collections.Generic.IEnumerable<int> values,
                [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(values))] string text = "") => text;

            internal static int[] Pair(int x) => [x, -x];

            internal static System.Collections.Generic.IEnumerable<int> Differences(int[] source) =>
                from first in source
                from second in Pair(first)
                select first - second;
        }

        internal sealed class Provider {
            public Provider Bind(Func<int, Provider> next) => this;
            public Provider SelectMany(Func<int, Provider> next, Func<int, int, int> select) => next(1);

            internal Provider Read(Provider other) =>
                from item in this
                from value in other
                select value;
        }
        """);

    [Fact]
    public Task AnOverloadFromAnotherAssemblyCanChangeTheResultWithoutChangingItsType()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Generic;
        using System.Linq;

        internal static class Expansion {
            internal static IEnumerable<int> SelectMany(this int[] values, Func<int, IEnumerable<int>> expand) =>
                values.Length == 0 ? [] : expand(values[0]);

            internal static IEnumerable<int> All(int[] values, Func<int, IEnumerable<int>> expand) =>
                from value in values
                from item in expand(value)
                select item;
        }
        """);
}
