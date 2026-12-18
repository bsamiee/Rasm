using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.MutableState;

public sealed class SelfNestingStateTests : CodeFixVerifier<SelfNestingStateRule, CSharpCodeFix, CSharpCodeFixTest<SelfNestingStateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyWrappingThePreviousStateMakesStructuralConvergenceImpossible()
        => VerifyAnalyzerAsync(
            """
            internal abstract record Shape;
            internal sealed record Union(Shape Left, Shape Right) : Shape;

            internal static class Closure {
                internal static Shape Growing(Shape current, Shape step) {
                    while (true) {
                        Shape next = {|TRZ3021:new Union(step, current)|};
                        if (next.Equals(current)) return current;
                        current = next;
                    }
                }

                internal static Union Stable(Union current, Shape step) {
                    while (true) {
                        Union next = new Union(step, current.Right);
                        if (next.Equals(current)) return current;
                        current = next;
                    }
                }

                internal static void Deferred(Shape current, Shape step, System.Func<bool> advance, System.Action<System.Action> queue) {
                    while (advance()) {
                        Shape next = new Union(step, current);
                        if (next.Equals(current)) break;
                        queue(() => current = next);
                    }
                }

                internal static Shape Bounded(Shape current, Shape step, Shape stop, int depth) {
                    for (int index = 0; index < depth && current != stop; index++)
                        current = new Union(step, current);
                    return current;
                }
            }
            """);
}
