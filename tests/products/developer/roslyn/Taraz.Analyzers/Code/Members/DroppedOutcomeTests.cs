using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DroppedOutcomeTests : CSharpAnalyzerVerifier<DroppedOutcomeRule> {
    [Fact]
    public Task ReportsAnObjectReadAfterTheDroppedAnswer() => VerifyAnalyzerAsync(
        """
        #nullable disable
        internal sealed class Node { internal string Label => ""; }

        internal sealed class Graph {
            internal bool Find(int key, out Node node) => (node = key > 0 ? new Node() : null) is not null;
            internal bool Scale(out double factor) => (factor = 1d) > 1d;
        }

        internal static class Sites {
            internal static string Discarded(Graph graph) {
                _ = {|TRZ3040:graph.Find(1, out Node node)|};
                return node.Label;
            }

            internal static string Stated(Graph graph) {
                {|TRZ3040:graph.Find(1, out Node node)|};
                return node.Label;
            }

            internal static System.Func<object, int, string> Subscribed(Graph graph) => (_, key) => {
                _ = {|TRZ3040:graph.Find(key, out Node node)|};
                return node.Label;
            };

            internal static string Tested(Graph graph) => graph.Find(1, out Node node) ? node.Label : "";

            internal static Node Passed(Graph graph) {
                graph.Find(1, out Node node);
                return node;
            }

            internal static double Scaled(Graph graph) {
                graph.Scale(out double factor);
                return factor;
            }
        }
        """);
}
