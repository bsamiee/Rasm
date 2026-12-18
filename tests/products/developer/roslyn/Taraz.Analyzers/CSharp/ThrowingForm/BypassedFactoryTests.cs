using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.ThrowingForm;

public sealed class BypassedFactoryTests : CodeFixVerifier<BypassedFactoryRule, CSharpCodeFix, CSharpCodeFixTest<BypassedFactoryRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RequiresAFactoryThatTestsWhatTheConstructorTakes() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        public sealed record Extent(double Low, double High) {
            public static Fin<Extent> From(double low, double high)
                => guard<Error>(low < high, () => Error.New("empty")).ToFin().Map(_ => {|TRZ3042:new Extent(low, high)|});
        }

        public sealed record Amount(int Cents) {
            public static Option<Amount> Checked(int cents) => cents >= 0 ? Some({|TRZ3042:new Amount(cents)|}) : None;
        }

        public sealed record Ratio {
            private Ratio(double value) => Value = value;

            public double Value { get; }

            public static Option<Ratio> From(double value) => value > 0d ? Some(new Ratio(value)) : None;
        }

        public sealed record Pending {
            public Pending(int count) => Read = () => count > 0 ? count : throw new ArgumentOutOfRangeException(nameof(count));
            public Func<int> Read { get; }
            public static Option<Pending> From(int count) => count > 0 ? Some({|TRZ3042:new Pending(count)|}) : None;
        }

        public sealed record Checked {
            public Checked(double value) => Value = value > 0d ? value : throw new ArgumentOutOfRangeException(nameof(value));

            public double Value { get; }

            public static Option<Checked> From(double value) => value > 0d ? Some(new Checked(value)) : None;
        }

        public sealed record Document(string Text) {
            public static Fin<Document> Parsed(string source) => source.Length > 0 ? new Document(source.Trim()) : Error.New("blank");
            public static Fin<Document> Lifted(string text) => new Document(text);
        }
        """);
}
