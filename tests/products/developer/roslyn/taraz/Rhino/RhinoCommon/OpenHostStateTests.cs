using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Tests.Rhino.RhinoCommon;

public sealed class OpenHostStateTests : CodeFixVerifier<OpenHostStateRule, RhinoCodeFix, CSharpCodeFixTest<OpenHostStateRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnePopCannotRestoreTwoNestedTransforms()
        => VerifyAnalyzerAsync("""
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Layers {
            internal static void LeaksOuter(DisplayPipeline display, Transform outer, Transform inner) {
                {|#0:display.PushModelTransform(outer)|};
                try {
                    display.PushModelTransform(inner);
                } finally {
                    display.PopModelTransform();
                }
            }

            internal static void RestoresBoth(DisplayPipeline display, Transform outer, Transform inner, System.Action draw) {
                display.PushModelTransform(outer);
                try {
                    display.PushModelTransform(inner);
                    try {
                        draw();
                    } finally {
                        display.PopModelTransform();
                    }
                } finally {
                    display.PopModelTransform();
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("DisplayPipeline.PushModelTransform", "DisplayPipeline.PopModelTransform"));

    [Fact]
    public Task ViewportPushesAndDynamicViewChangesCloseOnTheSameViewOnEveryPath()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Display;
        using Rhino.DocObjects;

        internal static class Views {
            internal static void Zoomed(RhinoViewport viewport, Action zoom) {
                {|#0:viewport.PushViewProjection()|};
                zoom();
                viewport.PopViewProjection();
            }

            internal static void Restored(RhinoViewport viewport, Action zoom) {
                viewport.PushViewProjection();
                try {
                    zoom();
                } finally {
                    viewport.PopViewProjection();
                }
            }

            internal static void Planed(RhinoViewport viewport, ConstructionPlane plane) => {|#1:viewport.PushConstructionPlane(plane)|};

            internal static void Dragged(RhinoView view, Action drag) {
                {|#2:view.BeginDynamicViewChange()|};
                drag();
                view.EndDynamicViewChange();
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoViewport.PushViewProjection", "RhinoViewport.PopViewProjection"),
        Diagnostic().WithLocation(1).WithArguments("RhinoViewport.PushConstructionPlane", "RhinoViewport.PopConstructionPlane"),
        Diagnostic().WithLocation(2).WithArguments("RhinoView.BeginDynamicViewChange", "RhinoView.EndDynamicViewChange"));

    [Fact]
    public Task ObjectEffectsExpireWithTheObjectWhileADepthPushSurvivesIt()
        => VerifyAnalyzerAsync("""
        using System.Drawing;
        using Rhino.Display;

        internal sealed class Highlight : DisplayConduit {
            protected override void PreDrawObject(DrawObjectEventArgs e) {
                DisplayPipelineAttributes style = e.Display.DisplayPipelineAttributes;
                style.SetColorFadeEffect(Color.White, 0.25f);
                style.SetDitherTransparencyEffect(0.5f);
                style.SetDiagonalHatchEffect(0.75f, 2f);
                {|#0:e.Display.PushDepthTesting(false)|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("DisplayPipeline.PushDepthTesting", "DisplayPipeline.PopDepthTesting"));

    [Fact]
    public Task AnExceptionDuringDrawingSkipsAnOrdinaryPopButRunsAFinally()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Overlay {
            internal static void Draw(DisplayPipeline display, Transform frame, Action draw) {
                {|TRZ2020:display.PushModelTransform(frame)|};
                draw();
                display.PopModelTransform();
            }

            internal static void Guarded(DisplayPipeline display, Transform frame, Action draw) {
                display.PushModelTransform(frame);
                try {
                    draw();
                } finally {
                    display.PopModelTransform();
                }
            }
        }
        """);

    [Fact]
    public Task AnUndoRecordRequiresItsOwnDocumentAndItsOwnSerial()
        => VerifyAnalyzerAsync("""
        using Rhino;

        internal static class Undo {
            internal static void WrongDocument(RhinoDoc first, RhinoDoc second) {
                uint serial = {|#0:first.BeginUndoRecord("Move")|};
                if (serial != 0) second.EndUndoRecord(serial);
            }

            internal static void WrongSerial(RhinoDoc doc, uint earlier) {
                uint serial = {|TRZ2020:doc.BeginUndoRecord("Move")|};
                if (serial != 0) doc.EndUndoRecord(earlier);
            }

            internal static void Dropped(RhinoDoc? doc) => doc?{|TRZ2020:.BeginUndoRecord("Move")|};

            internal static void Recorded(RhinoDoc doc, System.Action edit) {
                uint serial = doc.BeginUndoRecord("Move");
                if (serial == 0) return;
                try {
                    edit();
                } finally {
                    doc.EndUndoRecord(serial);
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoDoc.BeginUndoRecord", "RhinoDoc.EndUndoRecord"));

    [Fact]
    public Task ARejectedChunkNeedsNoEndButAnAcceptedChunkMustEndEvenWhenEmpty()
        => VerifyAnalyzerAsync("""
        using Rhino.FileIO;

        internal static class Archive {
            internal static void Partial(BinaryArchiveWriter writer, uint code, bool empty) {
                if (!{|#0:writer.BeginWrite3dmChunk(code, 1, 0)|}) return;
                if (empty) return;
                writer.WriteInt(1);
                writer.EndWrite3dmChunk();
            }

            internal static void Complete(BinaryArchiveWriter writer, uint code, bool empty) {
                if (!writer.BeginWrite3dmChunk(code, 1, 0)) return;
                if (!empty) writer.WriteInt(1);
                writer.EndWrite3dmChunk();
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("BinaryArchiveWriter.BeginWrite3dmChunk", "BinaryArchiveWriter.EndWrite3dmChunk"));

    [Fact]
    public Task CancellationMustRestoreTheStateFromBeforeSolutionsWereDisabled()
        => VerifyAnalyzerAsync("""
        using System.Threading;
        using Grasshopper2.Doc;

        internal static class Batch {
            internal static void Late(CancellationToken token) {
                {|#0:SolutionServer.EnableSolutions = false|};
                bool previous = SolutionServer.EnableSolutions;
                try {
                    token.ThrowIfCancellationRequested();
                } finally {
                    SolutionServer.EnableSolutions = previous;
                }
            }

            internal static void Saved(CancellationToken token) {
                bool previous = SolutionServer.EnableSolutions;
                SolutionServer.EnableSolutions = false;
                try {
                    token.ThrowIfCancellationRequested();
                } finally {
                    SolutionServer.EnableSolutions = previous;
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("SolutionServer.EnableSolutions", "SolutionServer.EnableSolutions"));

    [Fact]
    public Task OnlyTheEditedContentCanEndItsChange()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Render;

        internal static class Materials {
            internal static void Replace(RenderContent left, RenderContent right, Action change) {
                {|#0:left.BeginChange(RenderContent.ChangeContexts.Program)|};
                try {
                    right.BeginChange(RenderContent.ChangeContexts.Program);
                    try {
                        change();
                    } finally {
                        right.EndChange();
                    }
                } finally {
                    right.EndChange();
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"));

    [Fact]
    public Task AReleaseAttachedAfterAcquisitionCanBeSkippedBeforeItStarts()
        => new CSharpCodeFixTest<OpenHostStateRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { ("/MemberRoles.Fixture.txt", "O:Cleanups.Ensuring;Cleanup") } },
            TestCode = """
                using LanguageExt;
                using LanguageExt.Traits;
                using Rhino.Render;
                using static LanguageExt.Prelude;

                internal static class Cleanups {
                    extension<T>(IO<T> body) {
                        internal IO<T> Ensuring<X>(K<IO, X> cleanup) => body.Finally(cleanup);
                    }
                }

                internal static class Edits {
                    internal static IO<Unit> Late(RenderContent content, IO<Unit> work)
                        => IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program))
                        >> {|#0:work.Ensuring(IO.lift(content.EndChange))|};

                    internal static IO<Unit> Sequential(RenderContent content, IO<Unit> work)
                        => IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)) >> work >> {|#1:IO.lift(content.EndChange)|};

                    internal static IO<Unit> Scoped(RenderContent content, IO<Unit> work)
                        => use(IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(content.EndChange)).Bind(_ => work).Bracket();
                }
                """,
            ExpectedDiagnostics = {
                Diagnostic().WithLocation(0).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
                Diagnostic().WithLocation(1).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task APostDrawCallbackMustPopTheSameStackItsPreDrawCallbackPushed()
        => VerifyAnalyzerAsync("""
        using Rhino.Display;

        internal sealed class Overlay : DisplayConduit {
            protected override void PreDrawObjects(DrawEventArgs e) {
                e.Display.Push2dProjection();
                {|TRZ2020:e.Display.PushDepthWriting(false)|};
            }

            protected override void PostDrawObjects(DrawEventArgs e) => e.Display.PopProjection();
        }
        """);

    [Fact]
    public Task EnablingRedrawUnconditionallyLosesAnOuterSuspension()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;

        internal static class Batch {
            internal static void Reset(RhinoDoc doc, Action edit) {
                {|TRZ2020:doc.Views.RedrawEnabled = false|};
                try {
                    edit();
                } finally {
                    doc.Views.RedrawEnabled = true;
                }
            }

            internal static void Restore(RhinoDoc doc, Action edit) {
                var views = doc.Views;
                bool enabled = views.RedrawEnabled;
                views.RedrawEnabled = false;
                try {
                    edit();
                } finally {
                    views.RedrawEnabled = enabled;
                }
            }
        }
        """);

    [Fact]
    public Task AnUnsupportedChunkVersionStillRequiresAnEndAfterOpening()
        => VerifyAnalyzerAsync("""
        using Rhino.FileIO;

        internal static class Archive {
            internal static bool Read(BinaryArchiveReader reader, uint code) {
                if (!{|TRZ2020:reader.BeginRead3dmChunk(code, out int major, out _)|}) return false;
                if (major != 1) return false;
                return reader.EndRead3dmChunk(false);
            }

            internal static bool Skip(BinaryArchiveReader reader, uint code)
                => reader.BeginRead3dmChunk(code, out _, out _) && reader.EndRead3dmChunk(true);
        }
        """);

    [Fact]
    public Task AnEarlyReturnMustBalanceIndentationOnTheOriginalLog()
        => VerifyAnalyzerAsync("""
        using Rhino.FileIO;

        internal static class Report {
            internal static void Section(TextLog log, TextLog other, bool skip) {
                {|TRZ2020:log.PushIndent()|};
                if (skip) {
                    other.PopIndent();
                    return;
                }
                log.PopIndent();
            }

            internal static void Balanced(TextLog log, bool skip) {
                if (skip) return;
                log.PushIndent();
                log.PopIndent();
            }
        }
        """);
}
