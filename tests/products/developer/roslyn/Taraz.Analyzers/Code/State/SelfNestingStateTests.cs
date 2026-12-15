using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SelfNestingStateTests : CSharpAnalyzerVerifier<SelfNestingStateRule> {
    [Fact]
    public Task ReportsAFixedPointStateBuiltAroundItsLastValue()
        => VerifyAnalyzerAsync(
            """
            internal abstract record Shape;
            internal sealed record Union(Shape Left, Shape Right) : Shape;

            internal static class Closure {
                internal static Shape Grown(Shape start, Shape step) {
                    Shape shape = start;
                    while (true) {
                        Shape next = {|TRZ3021:new Union(shape, step)|};
                        if (next.Equals(shape)) return shape;
                        shape = next;
                    }
                }
            }
            """);

    [Fact]
    public Task KeepsAFixedPointStateRebuiltFromItsParts()
        => VerifyAnalyzerAsync(
            """
            internal abstract record Shape;
            internal sealed record Union(Shape Left, Shape Right) : Shape;

            internal static class Closure {
                internal static Shape Settled(Shape start, Shape step) {
                    Shape shape = start;
                    while (true) {
                        Shape next = new Union(step, step);
                        if (next.Equals(shape)) return shape;
                        shape = next;
                    }
                }
            }
            """);
}
