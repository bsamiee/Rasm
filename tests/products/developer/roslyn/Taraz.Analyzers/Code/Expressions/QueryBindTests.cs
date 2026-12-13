using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QueryBindTests : CSharpCodeFixVerifier<QueryBindAnalyzer, ExpressionsCodeFix> {

    [Fact]
    public Task KeepsTheReceiverWithTheContinuationAndItsEnclosingScope() => VerifyCodeFixAsync(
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

            internal static IO<int> Then(IO<int> source, IO<int> next)
                => {|TRZ3121:from item in source
                   from value in /* deferred */ next
                   select value|};
        }
        """,
        """
        using System;
        using LanguageExt;

        internal static class Steps {
            internal static IO<int> Read(IO<int> source, Func<int, IO<int>> body)
                => source.Bind(body).Bracket();

            internal static IO<int> Next(IO<int> source)
                => source.Bind(static item => IO.pure(item + 1));

            internal static IO<int> Then(IO<int> source, IO<int> next)
                => source.Bind(_ => /* deferred */ next);
        }
        """);

    [Fact]
    public Task KeepsUnrelatedQueryProvidersWithTheSameReturnType() => VerifyAnalyzerAsync(
        """
        using System;

        internal sealed class Provider {
            public Provider Bind(Func<int, Provider> next) => this;
            public Provider SelectMany(Func<int, Provider> next, Func<int, int, int> select) => next(1);

            internal Provider Read(Provider other) =>
                from item in this
                from value in other
                select value;
        }
        """);
}
