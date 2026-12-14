using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class BypassedFactoryTests : CSharpAnalyzerVerifier<BypassedFactoryRule> {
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

        public sealed record Ratio {
            private Ratio(double value) => Value = value;

            public double Value { get; }

            public static Option<Ratio> From(double value) => value > 0d ? Some(new Ratio(value)) : None;
        }

        public sealed record Trusted {
            internal Trusted(double value) => Value = value;

            public double Value { get; }

            public static Option<Trusted> From(double value) => value > 0d ? Some(new Trusted(value)) : None;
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
