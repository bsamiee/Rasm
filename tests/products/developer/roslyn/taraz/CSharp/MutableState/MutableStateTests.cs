using Taraz.CSharp.State;
using Xunit;

namespace Taraz.Tests.CSharp.MutableState;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MutableStateTests : CSharpRuleTest<MutableStateRule> {
    [Fact]
    public Task ReportsASettableMemberAndWritableStaticState()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            public sealed class Viewport {
                public List<int> {|TNET0301:Items|} { get; set; } = [];
                public System.Collections.Immutable.IImmutableList<int> {|TNET0301:Frozen|} { get; set; } = System.Collections.Immutable.ImmutableList<int>.Empty;
                public double {|TNET0301:Zoom|} { get; set; }
                private static int {|TNET0301:s_count|};
                public static event System.Action? {|TNET0301:Changed|};

                internal static int Counted() => ++s_count;

                internal static void Raise() => Changed?.Invoke();
            }

            public record Frame {
                internal int {|TNET0301:_width|};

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
