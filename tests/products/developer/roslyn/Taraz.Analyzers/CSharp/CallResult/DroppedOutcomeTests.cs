using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.CallResult;

public sealed class DroppedOutcomeTests : CodeFixVerifier<DroppedOutcomeRule, CSharpCodeFix, CSharpCodeFixTest<DroppedOutcomeRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsAValueReadAfterADroppedOutcome()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Collections.Generic;
            using Rhino.Display;
            using Rhino.Geometry;
            using Rhino.PlugIns;

            internal sealed class Node {
                internal string Label => "";
            }

            internal sealed class Graph {
                internal bool Find(int key, out Node? node) => (node = key > 0 ? new Node() : null) is not null;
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

                internal static Func<object, int, string> Subscribed(Graph graph) => (sender, key) => {
                    _ = {|TRZ3040:graph.Find(key, out Node? node)|};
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
                    {|TRZ3040:Count.Validate(raw, null, out Count? count)|};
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
                    {|TRZ3040:graph.Find(1, out Node? node)|};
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
                        _ = {|TRZ3040:graph.Scale(divisor, out double ratio)|};
                        return factor * ratio;
                    }
                }
                """,
            TestState = { AdditionalFiles = { ("/DefinedOutputs.Fixture.txt", "M:Graph.Scale(System.Double@)") } },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AReplacementOnOneExitLeavesTheOtherExitReadingTheDroppedOutput()
        => VerifyAnalyzerAsync(
            """
            using Rhino.Display;
            using Rhino.Geometry;

            internal static class Camera {
                internal static Point3d Origin(RhinoViewport view, bool reset) {
                    Plane frame;
                    _ = {|TRZ3040:view.GetCameraFrame(out frame)|};
                    if (reset) frame = Plane.WorldXY;
                    return frame.Origin;
                }

                internal static Point3d Fallback(RhinoViewport view) =>
                    view.GetCameraFrame(out Plane frame) ? frame.Origin : Point3d.Unset;
            }
            """);
}
