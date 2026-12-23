using Rasm.RhinoCommon.Widgets.Interaction;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record ControlBay(double Span);

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class ShownWidgetBenchmarks {
    private static readonly TimeSpan s_frameTimeout = TimeSpan.FromSeconds(2d);
    private RhinoBenchHost.Scope? _scope;
    private IO<Unit>? _redraw;
    private IO<Unit>? _verify;

    [Params(4, 16, 64, 256)]
    public int Widgets { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => ((_redraw, _verify), _scope) = RhinoBenchHost.OpenSession(
            DisplayBenchHarness.InDocument(document => IO.lift(environment =>
                    DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 128, BrepCount: 16, MeshResolution: 32), environment.Token))
                .Bind(scene => DisplayBenchHarness.InViewport(document, nameof(ShownWidgetBenchmarks), new Size(1_280, 720),
                    view => Prepared(document, view, scene.Bounds), DisplayModeDescription.ShadedId, Some(scene.Bounds)))),
            cancellationToken: Cancellation);

    [Benchmark]
    public Unit RedrawToOverlay() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_redraw));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private IO<(IO<Unit> Redraw, IO<Unit> Verify)> Prepared(RhinoDoc document, RhinoView view, BoundingBox scene)
        => from warmed in DisplayBenchHarness.WarmUp(view)
           from camera in IO.lift(() => Cameras(view.MainViewport)).OnMainThread
           from frames in DisplayBenchHarness.OverlayFrames.Observe(view)
           let capture = frames.Redrawn(camera.Target, _ => camera.Opening, s_frameTimeout) >> Captured(view)
           from bare in capture
           from shown in IO.lift(() => Shown(document, view, scene)).Flatten().OnMainThread
           from served in IO.lift(() => DigestValidator.Require(nameof(RedrawToOverlay),
               shown.Count == Widgets && shown.ForAll(static widget => widget.Unserved is WidgetNeeds.None && widget.IsPresented)))
           let bounds = shown.MapM(static widget => widget.Bounds).OnMainThread.Map(BoundsDigest)
           from expected in bounds
           let verify = from held in bounds
                        from laidOut in IO.lift(() => DigestValidator.RequireEqual(nameof(ShownWidget.Bounds), expected, held))
                        from painted in capture
                        from different in IO.lift(() => {
                            DigestValidator.RequireEqual(nameof(RedrawToOverlay), bare.Size, painted.Size);
                            DigestValidator.Require("Live widget pixels changed", bare.Digest != painted.Digest);
                        })
                        select unit
           from retained in verify
           let redraw = frames.Redrawn(camera.Target,
               location => location.EpsilonEquals(camera.Opening, RhinoMath.ZeroTolerance) ? camera.Shifted : camera.Opening, s_frameTimeout)
           select (redraw, DisplayBenchHarness.Audited(document, nameof(RedrawToOverlay), verify));

    private IO<Seq<ShownWidget>> Shown(RhinoDoc doc, RhinoView view, BoundingBox scene) {
        WidgetHost.Overlay host = new() { Document = Some(doc), View = new ViewScope.One(new ViewportTarget.Id(view.MainViewport.Id)) };
        int columns = (int)double.Ceiling(double.Sqrt(Widgets));
        Vector3d cell = scene.Diagonal / columns;
        return toSeq(Range(0, Widgets)).MapM(index => {
            Point3d origin = new(
                scene.Min.X + (index % columns + 0.5d) * cell.X,
                scene.Min.Y + (index / columns + 0.5d) * cell.Y,
                scene.Max.Z);
            return new WidgetDefinition<ControlBay>(state => Handles.Along(
                    state.Of(static bay => bay.Span).Within(0d, 10d), new Ray3d(origin, Vector3d.ZAxis)))
                .Show(new WidgetSource<ControlBay>.State(StateSource.Held(new ControlBay(1d + index % 5)), host));
        });
    }

    private ulong BoundsDigest(Seq<BoundingBox> boxes) {
        DigestValidator.Require(nameof(ShownWidget.Bounds), boxes.ToImmutableHashSet().Count == Widgets && boxes.ForAll(static box => box.IsValid));
        return DigestValidator.RequireNonZeroDigest(nameof(ShownWidget.Bounds), DigestValidator.HashSpan(boxes.AsSpan()));
    }

    private static (Point3d Target, Point3d Opening, Point3d Shifted) Cameras(RhinoViewport viewport) {
        Point3d target = viewport.CameraTarget;
        Point3d opening = viewport.CameraLocation;
        Point3d shifted = Transform.Rotation(RhinoMath.ToRadians(1d), viewport.CameraUp, target) * opening;
        DigestValidator.Require(nameof(RedrawToOverlay), !opening.EpsilonEquals(shifted, RhinoMath.ZeroTolerance));
        return (target, opening, shifted);
    }

    private static IO<(Size Size, ulong Digest)> Captured(RhinoView view)
        => (from bitmap in use(IO.lift(() => view.DisplayPipeline.FrameBuffer ?? throw new InvalidDataException("The live viewport framebuffer is empty.")))
            let size = bitmap.Size
            from rows in use(() => bitmap.LockBits(new Rectangle(default, size), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb), bitmap.UnlockBits)
            select (size, CaptureDigest(rows, size))).Bracket().OnMainThread;

    private static unsafe ulong CaptureDigest(BitmapData rows, Size size) {
        int count = checked(size.Width * size.Height);
        return rows.Stride == checked(size.Width * sizeof(int))
            ? DigestValidator.HashSpan(new ReadOnlySpan<int>((void*)rows.Scan0, count))
            : Pitched();

        ulong Pitched() {
            int[] actual = GC.AllocateUninitializedArray<int>(count);
            toSeq(Range(0, size.Height)).Iter(y => Marshal.Copy(rows.Scan0 + checked((nint)y * rows.Stride), actual, y * size.Width, size.Width));
            return DigestValidator.HashSpan(actual);
        }
    }
}
