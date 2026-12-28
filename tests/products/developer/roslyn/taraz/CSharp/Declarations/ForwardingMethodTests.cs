using Taraz.CSharp.Declarations;
using Xunit;

namespace Taraz.Tests.CSharp.Declarations;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ForwardingMethodTests : CSharpRuleTest<SingleReaderRule> {
    [Fact]
    public Task ReportsDirectCallsWhenEveryUseBindsTheSameOverload()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal static class Source {
            internal static int Step(int value) => value + 1;
            internal static T Same<T>(T value) => value;
            internal static int Choose(object value) => 1;
            internal static int Choose(string value) => value.Length;
        }

        internal static class Forward {
            internal static int {|#0:Shift|}(int value) => Source.Step(value);
            internal static T {|#1:Identity|}<T>(T value) => Source.Same(value);
            internal static int Mixed(object value) => Source.Choose(value);
            internal static int {|#2:Rename|}(int argument) => Source.Step(argument);
            internal static int WithDefault(int value = 3) => Source.Step(value);
            internal static int AsGroup(int value) => Source.Step(value);
            internal static int Adjust(int value) => Source.Step(value + 1);
            internal static int Resolve(int value) => Hidden(value);
            internal static int Lowered(int value) => Hidden(value + 1);
            private static int Hidden(int value) => value - 1;
        }

        internal static class Initialized {
            static Initialized() => Console.WriteLine("initialized");
            internal static int Shift(int value) => Source.Step(value);
        }

        internal static class Consumer {
            internal static int Direct(int seed) => Forward.Shift(seed) + Forward.Shift(seed + 1);
            internal static int Generic(int seed) => Forward.Identity(seed) + Forward.Identity<int>(seed);
            internal static int Mixed(object value) => Forward.Mixed(value) + Forward.Mixed("narrow") + Source.Choose(value);
            internal static int Named(int seed) => Forward.Rename(argument: seed) + Forward.Rename(seed);
            internal static int Defaults() => Forward.WithDefault() + Forward.WithDefault(0);
            internal static (Func<int, int>, int) Bind() => (Forward.AsGroup, Forward.AsGroup(1));
            internal static int Changed(int seed) => Forward.Adjust(seed) + Forward.Adjust(seed + 1);
            internal static int Access(int seed) => Forward.Resolve(seed) + Forward.Resolve(seed + 1);
            internal static int Start(int seed) => Initialized.Shift(seed) + Initialized.Shift(seed + 1);
        }
        """,
            Diagnostic("TNET0105").WithLocation(0).WithArguments("Forward.Shift", "Source.Step"),
            Diagnostic("TNET0105").WithLocation(1).WithArguments("Forward.Identity", "Source.Same"),
            Diagnostic("TNET0105").WithLocation(2).WithArguments("Forward.Rename", "Source.Step"));

    [Fact]
    public Task KeepsCallsWhoseIdentityOrSpellingIsObserved()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;

        internal static class Source {
            internal static int Step(int value) => value + 1;
        }

        internal static class Forward {
            internal static int Quoted(int value) => Source.Step(value);
            internal static int Spelled(int value) => Source.Step(value);
            internal static int Receiver(int value) => Source.Step(value);
            internal static int {|#0:Explicit|}(int value) => Source.Step(value);
        }

        internal static class Consumer {
            internal static Expression<Func<int, int>> Query() => value => Forward.Quoted(value);
            internal static int Execute(int value) => Forward.Quoted(value);
            internal static string Explain(int value) => Captured(Forward.Spelled(value)) + Captured(Forward.Spelled(value + 1));
            internal static string Extension(int value) => Forward.Receiver(value).Captured() + Forward.Receiver(value + 1).Captured();
            internal static string Authored(int value) => Captured(Forward.Explicit(value), "authored") + Captured(Forward.Explicit(value + 1), "authored");

            private static string Captured(this int value, [CallerArgumentExpression(nameof(value))] string text = "") => text;
        }
        """,
            Diagnostic("TNET0105").WithLocation(0).WithArguments("Forward.Explicit", "Source.Step"));

    [Fact]
    public Task MutuallyRecursiveForwardersHaveNoDirectTarget()
        => VerifyAnalyzerAsync(
            """
        internal static class Left {
            internal static int Step(int n) => Right.Step(n);
        }

        internal static class Right {
            internal static int Step(int n) => Left.Step(n);
        }

        internal static class Reader {
            internal static int Both(int n) => Left.Step(n) + Right.Step(n);
        }
        """);
}
