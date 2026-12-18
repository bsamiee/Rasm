using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

internal sealed record ControlBay(double Span);

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class ShownWidgetBenchmarks {
    private EnvIO? _scope;
    private IO<Unit>? _redraw;
    private IO<Unit>? _verify;

    [Params(4, 16, 64, 256)]
    public int Widgets { get; init; }

    [GlobalSetup]
    public void Prepare()
        => ((_redraw, _verify), _scope) = RhinoBenchHost.OpenSession(
            DisplayBenchHarness.InDocument(document =>
                from scene in IO.lift(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 128, BrepCount: 16, MeshResolution: 32)))
                from ready in DisplayBenchHarness.InViewport(document, nameof(ShownWidgetBenchmarks), new Size(1_280, 720),
                    view => Prepared(document, view, scene.Bounds), DisplayModeDescription.ShadedId, Some(scene.Bounds))
                select ready));

    [Benchmark]
    public Unit RedrawToForeground() => RhinoBenchHost.Run(DigestValidator.Required(_redraw));

    [GlobalCleanup]
    public void Verify() => DisplayBenchHarness.Verify(ref _scope, _verify);

    private IO<(IO<Unit> Redraw, IO<Unit> Verify)> Prepared(RhinoDoc document, RhinoView view, BoundingBox scene)
        => from warmed in DisplayBenchHarness.WarmUp(view)
           from bare in Captured(view)
           from shown in Shown(document, view, scene)
           from served in IO.lift(() => DigestValidator.Require(nameof(RedrawToForeground),
               shown.Count == Widgets && shown.ForAll(static widget => widget.Unserved is WidgetNeeds.None)))
           let bounds = shown.MapM(static widget => widget.Bounds).OnMainThread.Map(BoundsDigest)
           from overlaid in IO.lift(view.RedrawOverlays)
           from capture in Captured(view)
           from changed in IO.lift(() => {
               DigestValidator.RequireEqual(nameof(RedrawToForeground), bare.Size, capture.Size);
               DigestValidator.Require(nameof(RedrawToForeground), bare.Digest != capture.Digest);
           })
           from expected in bounds
           from painted in IO.lift(view.Redraw)
           let verify = bounds.Bind(digest => IO.lift(() => DigestValidator.RequireEqual(nameof(ShownWidget.Bounds), expected, digest)))
           from retained in verify
           select (CameraRedraw(view), DisplayBenchHarness.Audited(document, nameof(RedrawToForeground), verify));

    private IO<Seq<ShownWidget>> Shown(RhinoDoc doc, RhinoView view, BoundingBox scene) {
        using RhinoViewport viewport = view.MainViewport;
        WidgetHost.Overlay host = new() { Document = Some(doc), View = new ViewScope.One(new ViewportTarget.Id(viewport.Id)) };
        int columns = (int)double.Ceiling(double.Sqrt(Widgets));
        Vector3d cell = scene.Diagonal / columns;
        return toSeq(Range(0, Widgets)).MapM(index => {
            Point3d origin = new(
                scene.Min.X + (index % columns + 0.5d) * cell.X,
                scene.Min.Y + (index / columns + 0.5d) * cell.Y,
                scene.Max.Z);
            return new WidgetDefinition<ControlBay>(state => ((Widget)Handles.Along(
                    state.Of(static bay => bay.Span).Within(0d, 10d), new Ray3d(origin, Vector3d.ZAxis))) with { Output = true })
                .Show(new WidgetSource<ControlBay>.State(StateSource.Held(new ControlBay(1d + index % 5)), host));
        });
    }

    private ulong BoundsDigest(Seq<BoundingBox> boxes) {
        DigestValidator.Require(nameof(ShownWidget.Bounds), boxes.ToImmutableHashSet().Count == Widgets && boxes.ForAll(static box => box.IsValid));
        return DigestValidator.RequireNonZeroDigest(nameof(ShownWidget.Bounds), DigestValidator.HashSpan(boxes.AsSpan()));
    }

    private static IO<Unit> CameraRedraw(RhinoView view) {
        using RhinoViewport viewport = view.MainViewport;
        Point3d target = viewport.CameraTarget;
        Point3d opening = viewport.CameraLocation;
        Point3d shifted = Transform.Rotation(RhinoMath.ToRadians(1d), viewport.CameraUp, target) * opening;
        DigestValidator.Require(nameof(RedrawToForeground), !opening.EpsilonEquals(shifted, RhinoMath.ZeroTolerance));
        return DisplayBenchHarness.Redrawn(view, port => {
            Point3d location = port.CameraLocation.EpsilonEquals(opening, RhinoMath.ZeroTolerance) ? shifted : opening;
            port.SetCameraLocations(target, location);
            return actual => actual.CameraLocation.EpsilonEquals(location, RhinoMath.ZeroTolerance);
        }, TimeSpan.FromSeconds(2d));
    }

    private static IO<(Size Size, ulong Digest)> Captured(RhinoView view)
        => (from bitmap in use(IO.lift(() => view.CaptureToBitmap() ?? throw new InvalidDataException("The viewport capture is empty.")))
            let size = bitmap.Size
            from rows in use(() => bitmap.LockBits(new Rectangle(default, size), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb), bitmap.UnlockBits)
            select (size, CaptureDigest(rows, size))).Bracket().OnMainThread;

    private static ulong CaptureDigest(BitmapData rows, Size size) {
        int[] actual = GC.AllocateUninitializedArray<int>(checked(size.Width * size.Height));
        toSeq(Range(0, size.Height)).Iter(y => Marshal.Copy(rows.Scan0 + checked(y * rows.Stride), actual, y * size.Width, size.Width));
        return DigestValidator.HashSpan(actual);
    }
}
