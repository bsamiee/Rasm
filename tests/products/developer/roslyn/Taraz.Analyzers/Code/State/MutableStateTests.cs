using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MutableStateTests : CSharpAnalyzerVerifier<MutableStateRule> {
    [Fact]
    public Task ReportsASettableMemberAndWritableStaticState()
        => VerifyAnalyzerAsync(
            """
            public sealed class Viewport {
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
                public List<int> Items { get; set; } = [];
                private int _cache = 1;
                internal static int Count => s_count;
                internal int Cached => _cache;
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
