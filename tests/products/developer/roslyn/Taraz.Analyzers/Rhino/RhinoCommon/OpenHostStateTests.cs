extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OpenHostStateTests : CSharpAnalyzerVerifier<OpenHostStateRule> {
    [Fact]
    public Task ReportsHostStateLeftOpenOnAPathOutOfTheMember()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Drawing;
        using Grasshopper2.Doc;
        using Rhino;
        using Rhino.Display;
        using Rhino.FileIO;
        using Rhino.Geometry;
        using Rhino.Render;

        internal static class Opened {
            internal static void Pushed(DisplayPipeline display, Transform frame, Mesh mesh, bool hidden) {
                {|#0:display.PushModelTransform(frame)|};
                if (hidden) return;
                display.DrawMeshWires(mesh, Color.Black);
                display.PopModelTransform();
            }

            internal static void Changed(RenderContent content, Action edit, bool skip) {
                {|#1:content.BeginChange(RenderContent.ChangeContexts.Program)|};
                if (skip) return;
                edit();
                content.EndChange();
            }

            internal static void Chunked(BinaryArchiveWriter writer, uint code, bool empty) {
                {|#2:writer.BeginWrite3dmChunk(code, 1, 0)|};
                if (empty) return;
                writer.WriteInt(0);
                writer.EndWrite3dmChunk();
            }

            internal static void Paused(Action solve, bool cancelled) {
                {|#3:SolutionServer.EnableSolutions = false|};
                if (cancelled) return;
                solve();
                SolutionServer.EnableSolutions = true;
            }

            internal static void Dropped(RhinoDoc? doc, string name) => doc?{|#4:.BeginUndoRecord(name)|};

            internal static void Thrown(RhinoDoc doc, string name) {
                uint serial = {|#5:doc.BeginUndoRecord(name)|};
                if (name.Length == 0) throw new ArgumentException(name);
                doc.EndUndoRecord(serial);
            }

            internal static void Skipped(BinaryArchiveWriter writer, uint code, bool empty) {
                if (!{|#6:writer.BeginWrite3dmChunk(code, 1, 0)|}) return;
                if (empty) return;
                writer.WriteInt(0);
                writer.EndWrite3dmChunk();
            }

            internal static void Raised(DisplayPipeline display, Transform frame, Mesh mesh) {
                {|#7:display.PushModelTransform(frame)|};
                display.DrawMeshWires(mesh, Color.Black);
                display.PopModelTransform();
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("DisplayPipeline.PushModelTransform", "DisplayPipeline.PopModelTransform"),
        Diagnostic().WithLocation(1).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
        Diagnostic().WithLocation(2).WithArguments("BinaryArchiveWriter.BeginWrite3dmChunk", "BinaryArchiveWriter.EndWrite3dmChunk"),
        Diagnostic().WithLocation(3).WithArguments("SolutionServer.EnableSolutions", "SolutionServer.EnableSolutions"),
        Diagnostic().WithLocation(4).WithArguments("RhinoDoc.BeginUndoRecord", "RhinoDoc.EndUndoRecord"),
        Diagnostic().WithLocation(5).WithArguments("RhinoDoc.BeginUndoRecord", "RhinoDoc.EndUndoRecord"),
        Diagnostic().WithLocation(6).WithArguments("BinaryArchiveWriter.BeginWrite3dmChunk", "BinaryArchiveWriter.EndWrite3dmChunk"),
        Diagnostic().WithLocation(7).WithArguments("DisplayPipeline.PushModelTransform", "DisplayPipeline.PopModelTransform"));

    [Fact]
    public Task KeepsHostStateClosedInAFinallyAfterATestedResultOrInThePairedCallback()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Drawing;
        using Grasshopper2.Doc;
        using Rhino;
        using Rhino.Display;
        using Rhino.FileIO;
        using Rhino.Geometry;

        internal static class Closed {
            internal static void Popped(DisplayPipeline display, Transform frame, Mesh mesh, bool hidden) {
                display.PushModelTransform(frame);
                try {
                    if (hidden) return;
                    display.DrawMeshWires(mesh, Color.Black);
                } finally {
                    display.PopModelTransform();
                }
            }

            internal static void Tested(BinaryArchiveWriter writer, uint code) {
                if (!writer.BeginWrite3dmChunk(code, 1, 0)) return;
                writer.WriteInt(0);
                writer.EndWrite3dmChunk();
            }

            internal static void Written(BinaryArchiveWriter writer, uint code) {
                writer.BeginWrite3dmChunk(code, 1, 0);
                writer.WriteInt(0);
                writer.EndWrite3dmChunk();
            }

            internal static void Resumed(Action solve) {
                bool enabled = SolutionServer.EnableSolutions;
                SolutionServer.EnableSolutions = false;
                try {
                    solve();
                } finally {
                    SolutionServer.EnableSolutions = enabled;
                }
            }

            internal static void Recorded(RhinoDoc? doc, string name) {
                uint? serial = doc?.BeginUndoRecord(name);
                if (serial is > 0) doc!.EndUndoRecord(serial.Value);
            }
        }

        internal sealed class Shifted(Transform frame) : DisplayConduit {
            protected override void PreDrawObjects(DrawEventArgs e) => e.Display.PushModelTransform(frame);

            protected override void PostDrawObjects(DrawEventArgs e) => e.Display.PopModelTransform();
        }
        """);

    [Fact]
    public Task ReportsADisplayEffectLeftSetOnThePipelineAttributes()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Display;

        internal static class Drawing {
            internal static void Partial(DrawEventArgs draw, bool hide) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                DisplayPipelineAttributes held = attributes;
                {|#0:attributes.SetDitherTransparencyEffect(1f)|};
                if (hide) return;
                held.SetDitherTransparencyEffect(0f);
            }

            internal static void Distinct(DrawEventArgs draw, DrawEventArgs other) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                {|#1:attributes.SetDitherTransparencyEffect(1f)|};
                attributes = other.Display.DisplayPipelineAttributes;
                attributes.SetDitherTransparencyEffect(0f);
            }

            internal static void Unhandled(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                {|#2:attributes.SetDitherTransparencyEffect(1f)|};
                throw new InvalidOperationException();
            }

            internal static void CapturedTooLate(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                {|#3:attributes.SetDitherTransparencyEffect(1f)|};
                float changed = attributes.GetDitherTransparencyEffect();
                attributes.SetDitherTransparencyEffect(changed);
            }

            internal static void ConditionalLeak(DrawEventArgs draw, bool translucent) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                float amount = translucent ? 1f : 0f;
                {|#4:attributes.SetDitherTransparencyEffect(amount)|};
            }

            internal static void RestoresTheHatchPair(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                attributes.GetDiagonalHatchEffect(out float strength, out float width);
                attributes.SetDiagonalHatchEffect(1f, 2f);
                attributes.SetDiagonalHatchEffect(strength, width);
                {|#5:attributes.SetDiagonalHatchEffect(1f, 2f)|};
                attributes.SetDiagonalHatchEffect(width, strength);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("DisplayPipelineAttributes.SetDitherTransparencyEffect", "DisplayPipelineAttributes.SetDitherTransparencyEffect"),
        Diagnostic().WithLocation(1).WithArguments("DisplayPipelineAttributes.SetDitherTransparencyEffect", "DisplayPipelineAttributes.SetDitherTransparencyEffect"),
        Diagnostic().WithLocation(2).WithArguments("DisplayPipelineAttributes.SetDitherTransparencyEffect", "DisplayPipelineAttributes.SetDitherTransparencyEffect"),
        Diagnostic().WithLocation(3).WithArguments("DisplayPipelineAttributes.SetDitherTransparencyEffect", "DisplayPipelineAttributes.SetDitherTransparencyEffect"),
        Diagnostic().WithLocation(4).WithArguments("DisplayPipelineAttributes.SetDitherTransparencyEffect", "DisplayPipelineAttributes.SetDitherTransparencyEffect"),
        Diagnostic().WithLocation(5).WithArguments("DisplayPipelineAttributes.SetDiagonalHatchEffect", "DisplayPipelineAttributes.SetDiagonalHatchEffect"));

    [Fact]
    public Task KeepsADisplayEffectClearedOrRestoredOnEveryExit()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Drawing;
        using Rhino.Display;

        internal static class Drawing {
            internal static void Scoped(DrawEventArgs draw, bool hide) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                DisplayPipelineAttributes held = attributes;
                float cleared = 0f;
                try {
                    attributes.SetDitherTransparencyEffect(1f);
                    if (hide) return;
                } finally {
                    held.SetDitherTransparencyEffect(cleared);
                }
            }

            internal static void Exceptional(DrawEventArgs draw, bool failed) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                try {
                    attributes.SetDitherTransparencyEffect(1f);
                    if (failed) throw new InvalidOperationException();
                } finally {
                    attributes.SetDitherTransparencyEffect(0f);
                }
            }

            internal static void Saved(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                float previous = attributes.GetDitherTransparencyEffect();
                attributes.SetDitherTransparencyEffect(1f);
                attributes.SetDitherTransparencyEffect(previous);

                attributes.GetColorFadeEffect(out Color color, out float amount);
                attributes.SetColorFadeEffect(Color.White, 1f);
                attributes.SetColorFadeEffect(color, amount);
            }

            internal static void ConditionalAmount(DrawEventArgs draw, bool translucent) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                float amount = translucent ? 1f : 0f;
                attributes.SetDitherTransparencyEffect(amount);
                if (translucent) attributes.SetDitherTransparencyEffect(0f);
            }
        }
        """);

    [Fact]
    public Task ReportsAChangeWhoseCloseHangsOnLaterWork() => VerifyAsync(
        new() {
            TestCode = """
            using LanguageExt;
            using LanguageExt.Traits;
            using Rhino;
            using Rhino.Render;

            internal static class Cleanups {
                extension<T>(IO<T> body) {
                    internal IO<T> Ensuring<X>(K<IO, X> cleanup) => body.Finally(cleanup);
                }
            }

            internal static class Edits {
                internal static IO<Unit> Table(RhinoDoc doc, IO<Unit> work)
                    => IO.lift(() => doc.RenderMaterials.BeginChange(RenderContent.ChangeContexts.Program))
                    >> {|#0:work.Ensuring(IO.lift(doc.RenderMaterials.EndChange))|};

                internal static IO<Unit> Content(RenderContent content, IO<Unit> work)
                    => IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program))
                    >> {|#1:work.Ensuring(IO.lift(() => content.EndChange()))|};

                internal static IO<Unit> OtherContent(RenderContent left, RenderContent right, IO<Unit> work)
                    => IO.lift(() => left.BeginChange(RenderContent.ChangeContexts.Program))
                    >> {|#2:work.Ensuring(IO.lift(right.EndChange))|};

                internal static IO<Unit> Named(RenderContent content, IO<Unit> work) {
                    IO<Unit> begin = IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program));
                    IO<Unit> end = IO.lift(content.EndChange);
                    return begin >> {|#3:work.Ensuring(end)|};
                }

                internal static IO<Unit> Sequenced(RenderContent content, IO<Unit> work)
                    => IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)) >> work >> {|#4:IO.lift(content.EndChange)|};
            }
            """,
            GlobalConfig = """
                is_global = true
                taraz.release_members = O:Cleanups.Ensuring
                """,
        },
        Diagnostic().WithLocation(0).WithArguments("RenderMaterialTable.BeginChange", "RenderMaterialTable.EndChange"),
        Diagnostic().WithLocation(1).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
        Diagnostic().WithLocation(2).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
        Diagnostic().WithLocation(3).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
        Diagnostic().WithLocation(4).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"));

    [Fact]
    public Task KeepsAChangeAcquiredAndReleasedInOneBracket() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using Rhino;
        using Rhino.Render;
        using static LanguageExt.Prelude;

        internal static class Edits {
            internal static IO<Unit> Owned(RenderContent content, IO<Unit> work)
                => use(IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(content.EndChange)).Bind(_ => work).Bracket();

            internal static IO<Unit> Recorded(RhinoDoc doc, string name, IO<Unit> work)
                => use(() => doc.BeginUndoRecord(name), serial => doc.EndUndoRecord(serial)).Bind(_ => work).Bracket();
        }
        """);

    [Fact]
    public Task KeepsAPushWhosePopASiblingDelegateArgumentHolds() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.Display;

        internal static class Lowered {
            internal static Action<DisplayPipeline, Action> Tested(bool enabled)
                => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting());

            private static Action<DisplayPipeline, Action> Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop)
                => (pipeline, draw) => {
                    push(pipeline);
                    try {
                        draw();
                    } finally {
                        pop(pipeline);
                    }
                };
        }
        """);
}
