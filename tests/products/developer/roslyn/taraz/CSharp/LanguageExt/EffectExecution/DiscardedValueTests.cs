using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class DiscardedValueTests : CodeFixVerifier<DiscardedValueRule, CSharpCodeFix, CSharpCodeFixTest<DiscardedValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task DeletesAPureLeftOperandWhoseValueSequencingDrops()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;

        internal static class Sequences {
            internal static IO<string> Lifted(IO<string> next) => {|TRZ1029:IO.pure(1)|} >> next;
            internal static IO<string> Mapped(IO<int> first, IO<string> next) => {|TRZ1029:first.Map(static value => value + 1)|} >> next;
        }
        """,
            """
        using LanguageExt;

        internal static class Sequences {
            internal static IO<string> Lifted(IO<string> next) => next;
            internal static IO<string> Mapped(IO<int> first, IO<string> next) => first >> next;
        }
        """);

    [Fact]
    public Task SequencingMustKeepObservableWorkEvenWhenItsValueIsDiscarded()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;

        internal static class Sequences {
            internal static IO<int> Logged(IO<int> first, IO<Unit> log) => first.Map(static value => value + 1) >> log;
            internal static IO<string> Checked(IO<int> first, IO<string> next) => first.Map(static value => checked(value + 1)) >> next;
            internal static IO<string> Divided(IO<int> first, IO<string> next) => first.Map(static value => 1 / value) >> next;
            internal static IO<string> Read(IO<Lazy<int>> first, IO<string> next) => first.Map(static cell => cell.Value) >> next;
            internal static IO<string> Indexed(IO<int[]> first, IO<string> next) => first.Map(static row => row[0]) >> next;
            internal static IO<string> Scaled(IO<decimal> first, IO<string> next) => first.Map(static price => price * 2m) >> next;
            internal static IO<string> Printed(IO<int> first, IO<string> next) => first.Map(static value => { Console.WriteLine(value); return value; }) >> next;
        }
        """);

    [Fact]
    public Task AForeignShiftCanConsumeTheLeftValueEvenBesideAnIo()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal sealed record Batch(int Count) {
            public static IO<int> operator >>(Batch left, IO<int> right) => right.Map(value => value + left.Count);
            internal IO<int> Run(IO<int> right) => new Batch(1) >> right;
        }
        """);
}
