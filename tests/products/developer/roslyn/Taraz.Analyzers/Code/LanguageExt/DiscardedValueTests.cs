using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DiscardedValueTests : CSharpCodeFixVerifier<DiscardedValueRule> {
    [Fact]
    public Task DeletesAPureLeftOperandWhoseValueSequencingDrops() => VerifyCodeFixAsync(
        """
        using LanguageExt;

        internal static class Sequences {
            internal static IO<string> Lifted(IO<string> next) => {|#0:IO.pure(1)|} >> next;
            internal static IO<string> Mapped(IO<int> first, IO<string> next) => {|#1:first.Map(static value => value + 1)|} >> next;
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("IO.pure(1)", "next"),
            Diagnostic().WithLocation(1).WithArguments("first.Map(static value => value + 1)", "first"),
        ],
        """
        using LanguageExt;

        internal static class Sequences {
            internal static IO<string> Lifted(IO<string> next) => next;
            internal static IO<string> Mapped(IO<int> first, IO<string> next) => first >> next;
        }
        """);

    [Fact]
    public Task KeepsALeftValueAUnitRightKeepsOrAnEffectComputes() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;

        internal static class Sequences {
            internal static IO<int> Logged(IO<int> first, IO<Unit> log) => first.Map(static value => value + 1) >> log;
            internal static IO<string> Effectful(IO<int> first, IO<string> next) => first >> next;
            internal static IO<string> Printed(IO<int> first, IO<string> next) => first.Map(static value => { Console.WriteLine(value); return value; }) >> next;
        }
        """);
}
