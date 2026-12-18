using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.MutableState;

public sealed class MutableStateTests : CodeFixVerifier<MutableStateRule, CSharpCodeFix, CSharpCodeFixTest<MutableStateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsASettableMemberAndWritableStaticState()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            public sealed class Viewport {
                public List<int> {|TRZ3018:Items|} { get; set; } = [];
                public System.Collections.Immutable.IImmutableList<int> {|TRZ3018:Frozen|} { get; set; } = System.Collections.Immutable.ImmutableList<int>.Empty;
                public double {|TRZ3018:Zoom|} { get; set; }
                private static int {|TRZ3018:s_count|};
                public static event System.Action? {|TRZ3018:Changed|};

                internal static int Counted() => ++s_count;

                internal static void Raise() => Changed?.Invoke();
            }

            public record Frame {
                internal int {|TRZ3018:_width|};

                internal void Resize(int width) => _width = width;
            }

            """);

    [Fact]
    public Task KeepsInitReadonlyAndHostRequiredSetters()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            public sealed class Viewport {
                public double Zoom { get; init; }
                private static readonly int s_count = 1;
                public List<int> Items { get; init; } = [];
                internal static int Count => s_count;
            }

            public interface IHosted {
                int Width { get; set; }
            }

            public sealed class Hosted : IHosted {
                int IHosted.Width { get; set; }
            }

            public readonly record struct Pair(int Left, int Right);
            """);
}
