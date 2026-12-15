using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DroppedOutcomeTests : CSharpAnalyzerVerifier<DroppedOutcomeRule> {
    [Fact]
    public Task ReportsAValueReadAfterADroppedOutcome()
        => VerifyAnalyzerAsync(
            """
            #nullable disable
            using System;
            using System.Collections.Generic;
            using Rhino.Display;
            using Rhino.Geometry;
            using Rhino.PlugIns;

            internal sealed class Node {
                internal string Label => "";
            }

            internal sealed class Graph {
                internal bool Find(int key, out Node node) => (node = key > 0 ? new Node() : null) is not null;
            }

            internal static class Sites {
                internal static Plane Framed(RhinoViewport viewport) {
                    {|TRZ3040:viewport.GetCameraFrame(out Plane frame)|};
                    return frame;
                }

                internal static bool Silent(Guid id) {
                    {|TRZ3040:PlugIn.GetLoadProtection(id, out bool silent)|};
                    return silent;
                }

                internal static Vector3d Turned(Transform transform, Vector3d up) {
                    _ = {|TRZ3040:transform.GetQuaternion(out Quaternion turn)|};
                    return turn.Rotate(up);
                }

                internal static double Scaled(Dictionary<int, double> held) {
                    {|TRZ3040:held.TryGetValue(1, out double value)|};
                    return value;
                }

                internal static Func<object, int, string> Subscribed(Graph graph) => (_, key) => {
                    _ = {|TRZ3040:graph.Find(key, out Node node)|};
                    return node.Label;
                };
            }
            """);

    [Fact]
    public Task ReportsADroppedGeneratedValidate()
        => VerifyThinktectureAnalyzerAsync(
            """
            using Thinktecture;

            [ValueObject<int>]
            public sealed partial class Count { }

            internal static class Sites {
                internal static int Read(int raw) {
                    {|TRZ3040:Count.Validate(raw, null, out Count? count)|};
                    return count!.GetHashCode();
                }
            }
            """);

    [Fact]
    public Task KeepsAValueWrittenOrTestedBeforeItsRead()
        => VerifyAnalyzerAsync(
            """
            #nullable disable
            internal sealed class Node {
                internal string Label => "";
            }

            internal sealed class Graph {
                internal bool Find(int key, out Node node) => (node = key > 0 ? new Node() : null) is not null;
                internal bool Scale(out double factor) => (factor = 1d) > 1d;
            }

            internal static class Sites {
                internal static double Rewritten(Graph graph) {
                    graph.Scale(out double factor);
                    factor = 2d;
                    return factor;
                }

                internal static string Tested(Graph graph) {
                    graph.Find(1, out Node node);
                    return node is null ? "" : node.Label;
                }

                internal static string Branched(Graph graph) => graph.Find(1, out Node node) ? node.Label : "";
            }
            """);

    [Fact]
    public Task KeepsAMethodADefinedOutputsFileLists()
        => VerifyAsync(new() {
            TestCode = """
                internal sealed class Graph {
                    internal bool Scale(out double factor) => (factor = 1d) > 1d;
                }

                internal static class Sites {
                    internal static double Scaled(Graph graph) {
                        graph.Scale(out double factor);
                        return factor;
                    }
                }
                """,
            TestState = { AdditionalFiles = { ("/DefinedOutputs.Fixture.txt", "M:Graph.Scale(System.Double@)") } },
        });
}
