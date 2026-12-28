using Taraz.CSharp;
using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ControlFlow;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DroppedOutcomeTests : CSharpRuleTest<DroppedOutcomeRule> {
    [Fact]
    public Task ReportsAValueReadAfterADroppedOutcome()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Collections.Generic;

            internal sealed class Node {
                internal string Label => "";
            }

            internal sealed class Graph {
                internal bool Find(int key, out Node? node) => (node = key > 0 ? new Node() : null) is not null;
            }

            internal static class Sites {
                internal static DateTime Parsed(string text) {
                    {|TNET0205:DateTime.TryParse(text, out DateTime parsed)|};
                    return parsed;
                }

                internal static bool Enabled(string text) {
                    {|TNET0205:bool.TryParse(text, out bool enabled)|};
                    return enabled;
                }

                internal static long Elapsed(string text) {
                    _ = {|TNET0205:TimeSpan.TryParse(text, out TimeSpan span)|};
                    return span.Ticks;
                }

                internal static double Scaled(Dictionary<int, double> held) {
                    {|TNET0205:held.TryGetValue(1, out double value)|};
                    return value;
                }

                internal static Func<object, int, string> Subscribed(Graph graph) => (sender, key) => {
                    _ = {|TNET0205:graph.Find(key, out Node? node)|};
                    return node!.Label;
                };
            }
            """);

    [Fact]
    public Task ReportsADroppedGeneratedValidate()
        => new CSharpCodeFixTest<DroppedOutcomeRule, CSharpCodeFix> {
            TestCode = """
            using Thinktecture;

            [ValueObject<int>]
            public sealed partial class Count { }

            internal static class Sites {
                internal static int Read(int raw) {
                    {|TNET0205:Count.Validate(raw, null, out Count? count)|};
                    return count!.GetHashCode();
                }
            }
            """,
            Generators = MetadataReferences.Generators,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task OnlyTheSuccessfulBranchMayConsumeTheOutput()
        => VerifyAnalyzerAsync(
            """
            internal sealed class Node {
                internal string Label => "";
            }

            internal sealed class Graph {
                internal bool Find(int key, out Node? node) => (node = key > 0 ? new Node() : null) is not null;
                internal bool Scale(out double factor) => (factor = 1d) > 1d;
            }

            internal static class Sites {
                internal static double Rewritten(Graph graph) {
                    graph.Scale(out double factor);
                    factor = 2d;
                    return factor;
                }

                internal static string Tested(Graph graph) {
                    graph.Find(1, out Node? node);
                    return node is null ? "" : node.Label;
                }

                internal static string Inverted(Graph graph) {
                    {|TNET0205:graph.Find(1, out Node? node)|};
                    return node is null ? node!.Label : "";
                }

                internal static string Assigned(Graph graph, bool _) {
                    _ = graph.Find(1, out Node? node);
                    return _ ? node!.Label : "";
                }

                internal static string Branched(Graph graph) => graph.Find(1, out Node? node) ? node!.Label : "";
            }
            """);

    [Fact]
    public Task OnlyTheListedOverloadGuaranteesItsOutputOnFailure()
        => new CSharpCodeFixTest<DroppedOutcomeRule, CSharpCodeFix> {
            TestCode = """
                internal sealed class Graph {
                    internal bool Scale(out double factor) => (factor = 1d) > 1d;
                    internal bool Scale(int divisor, out double factor) => (factor = divisor > 0 ? 1d / divisor : 0d) > 0d;
                }

                internal static class Sites {
                    internal static double Scaled(Graph graph, int divisor) {
                        graph.Scale(out double factor);
                        _ = {|TNET0205:graph.Scale(divisor, out double ratio)|};
                        return factor * ratio;
                    }
                }
                """,
            TestState = { AdditionalFiles = { ("/MemberRoles.Fixture.txt", "M:Graph.Scale(System.Double@);FilledOutput") } },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AReplacementOnOneExitLeavesTheOtherExitReadingTheDroppedOutput()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal static class Dates {
                internal static long Ticks(string text, bool reset) {
                    DateTime parsed;
                    _ = {|TNET0205:DateTime.TryParse(text, out parsed)|};
                    if (reset) parsed = DateTime.UnixEpoch;
                    return parsed.Ticks;
                }

                internal static long Fallback(string text) =>
                    DateTime.TryParse(text, out DateTime parsed) ? parsed.Ticks : 0L;
            }
            """);
}
