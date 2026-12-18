using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraFrame(TextureLease Texture) : IDisposable {
    public Option<ToneField.Grid> Tones { get; init; }

    public void Dispose() => Texture.Dispose();
}

public closed record PictureProjection {
    public sealed record Matched : PictureProjection;
    public sealed record Standing : PictureProjection;
    public sealed record Worn(Option<Func<IO<TextureLease>>> Depth, float FallbackOpacity, int GridWidth, int GridHeight, float JumpThreshold) : PictureProjection;
}

public sealed record CameraPicture(CameraView Camera, object Identity, object Content, Func<Size, IO<CameraFrame>> Render) : Primitive {
    private static readonly UnitRect s_whole = new(UnitPoint.Start, UnitPoint.BottomTrailing);

    public PictureProjection Projection { get; init; } = new PictureProjection.Matched();
    public Option<UnitLine> Side { get; init; }
    public Option<UnitRect> Clip { get; init; }
    public Option<(TimeProvider Clock, Rasm.UI.Styling.TimingCurve Curve)> Transition { get; init; }
    public float Opacity { get; init; } = 1f;

    // --- [PLACEMENT]

    internal bool Stands(RhinoViewport viewport, Tolerances tolerances) {
        using ViewportInfo current = new(viewport);
        FrustumWindow window = Camera.Window;
        bool Close(double a, double b) => double.Abs(a - b) <= tolerances.Absolute;
        return (from pose in CameraPose.Of(current)
                from frame in FrustumWindow.Read(current)
                select Camera.Pose.Matches(pose, tolerances)
                    && Close(window.Left, frame.Left) && Close(window.Right, frame.Right)
                    && Close(window.Top, frame.Top) && Close(window.Bottom, frame.Bottom)).IfFail(alternative: false);
    }

    internal Seq<Point3d> Outline {
        get {
            Rectangle3d sheet = Camera.Sheet;
            (UnitPoint low, UnitPoint high) = Clip.IfNone(s_whole);
            Vector2 a = low.Vector;
            Vector2 b = high.Vector;
            Seq<Vector2> corners = [a, new(b.X, a.Y), b, new(a.X, b.Y)];
            return a.X >= b.X || a.Y >= b.Y ? [] : Side.Map(edge => Clipped(corners, edge)).IfNone(corners)
                .Map(uv => sheet.PointAt(uv.X, 1d - uv.Y)).Distinct().Strict();
        }
    }

    private static Seq<Vector2> Clipped(Seq<Vector2> corners, UnitLine edge) {
        Vector2 start = edge.From.Vector;
        Vector2 delta = edge.To.Vector - start;
        Vector2 normal = new(delta.Y, -delta.X);
        float SideOf(Vector2 point) => Vector2.Dot(normal, point - start);
        return corners.Map((point, i) => (From: point, To: corners[(i + 1) % corners.Count]))
            .Bind(pair => (SideOf(pair.From), SideOf(pair.To)) switch {
                ( >= 0f, >= 0f) => Seq(pair.From),
                ( < 0f, < 0f) => Seq<Vector2>(),
                var (from, to) => (from >= 0f ? Seq(pair.From) : Seq<Vector2>()).Add(Vector2.Lerp(pair.From, pair.To, from / (from - to))),
            });
    }

    private static SKRect Bounds(RhinoViewport viewport, Seq<Point3d> points) {
        Seq<Point2d> corners = points.Map(viewport.WorldToClient).Strict();
        return corners.IsEmpty ? SKRect.Empty : new SKRect((float)corners.Min(static p => p.X), (float)corners.Min(static p => p.Y),
            (float)corners.Max(static p => p.X), (float)corners.Max(static p => p.Y));
    }

    // --- [SHOWING]

    internal static IO<Unit> Shown(Atom<Seq<CameraPicture>> pictures, RhinoDoc document, Atom<HashMap<uint, ToneField.Grid>> tones)
        => OperatingSystem.IsMacOS()
            ? from scope in IO.env
              from tolerances in Tolerances.Read(document)
              let display = new Display(pictures, document, tones, tolerances, scope)
              from released in Scopes.Released(display.Dispose)
              from enabled in display.Enabled
              select unit
            : pictures.ValueIO.Bind(static held => held.IsEmpty ? unitIO : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));

    [SupportedOSPlatform("macos")]
    private sealed class Display(
        Atom<Seq<CameraPicture>> pictures, RhinoDoc document, Atom<HashMap<uint, ToneField.Grid>> tones, Tolerances tolerances, EnvIO scope) : IDisposable {
        private readonly Ref<HashMap<(uint View, object Id), Owned<(object Content, Size Size, CameraFrame Frame, Option<TextureLease> Depth)>>> _shown =
            Ref(HashMap<(uint, object), Owned<(object, Size, CameraFrame, Option<TextureLease>)>>());
        private readonly Ref<HashMap<(uint View, object Id), Owned<(object Content, Size Size, PictureProjection Projection)>>> _running =
            Ref(HashMap<(uint, object), Owned<(object, Size, PictureProjection)>>());
        private readonly Atom<HashMap<nint, Lazy<ViewportPresenter>>> _presenters = Atom(HashMap<nint, Lazy<ViewportPresenter>>());
        private readonly Atom<HashMap<(uint View, object Id), Rasm.UI.Mounting.Morph<UnitRect>>> _clips = Atom(HashMap<(uint, object), Rasm.UI.Mounting.Morph<UnitRect>>());

        internal IO<Unit> Enabled
            => new ViewConduit(
                new ConduitChannel.Drawn(FrameStage.Overlay, args => Draw(args, FrameStage.Overlay)),
                new ConduitChannel.Drawn(FrameStage.AfterObjects, args => Draw(args, FrameStage.AfterObjects)),
                new ConduitChannel.Drawn(FrameStage.Foreground, args => Draw(args, FrameStage.Foreground))).Enable(new Redraw.Overlays())
                >> HostEvent.Of(pictures).Within(current => Trim(key => !current.Exists(picture => picture.Identity.Equals(key.Id))))
                >> HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
                    .Within(args => Trim(key => key.View == args.View.RuntimeSerialNumber));

        public void Dispose() {
            toSeq(_presenters.Value.Values).Iter(static owned => ignore(owned.IsValueCreated ? fun(owned.Value.Dispose)() : unit));
            tones.Swap(static _ => HashMap<uint, ToneField.Grid>());
        }

        private IO<Unit> Trim(Func<(uint View, object Id), bool> removed)
            => from cleared in (toSeq(_running.Value.Keys) + toSeq(_shown.Value.Keys)).Distinct().Filter(removed)
                   .MapM(key => Scopes.Clear(_running, key) >> Scopes.Clear(_shown, key))
               from eased in _clips.SwapIO(held => held.Filter((key, _) => !removed(key)))
               let alive = toHashSet(toSeq(_shown.Value.Keys).Map(static key => key.View))
               from pruned in _grids.SwapIO(held => held.Filter((key, _) => alive.Contains(key.View)))
               from trimmed in tones.SwapIO(held => held.Filter((key, _) => alive.Contains(key)))
               select unit;

        private void Draw(DrawEventArgs args, FrameStage stage) {
            RhinoView? view = args.Viewport.ParentView;
            bool output = FrameStage.Completes(args.Display);
            if ((args.RhinoDoc ?? view?.Document)?.RuntimeSerialNumber != document.RuntimeSerialNumber
                || (view is null && !output) || (stage == FrameStage.Overlay && output) || (stage == FrameStage.Foreground && !output)) return;
            Seq<CameraPicture> active = pictures.Value.Filter(picture => picture.Opacity > 0f && (picture.Projection is PictureProjection.Matched
                ? stage != FrameStage.AfterObjects && picture.Stands(args.Viewport, tolerances)
                : stage == FrameStage.AfterObjects)).Strict();
            _ = (active.IsEmpty, output, view) switch {
                (true, false, { } shown) => Publish(shown.RuntimeSerialNumber, stage, None),
                (true, _, _) => unit,
                (false, _, _) => ignore(Session.Run(MetalFrame.Read(args.Display, tolerances.Absolute)
                    .Bind(frame => stage == FrameStage.Foreground && frame.Print.IsNone && !args.Display.IsInViewCapture
                        ? unitIO : Paint(args, frame, view, active, stage)).Bracket())),
            };
        }

        private IO<Unit> Paint(DrawEventArgs args, MetalFrame frame, RhinoView? view, Seq<CameraPicture> active, FrameStage stage)
            => (from encoder in frame.Encoder
                from device in frame.Device
                from queue in frame.Queue
                let presenter = _presenters.Swap(held => held.ContainsKey(device.Handle)
                    ? held
                    : held.Add(device.Handle, new Lazy<ViewportPresenter>(() => new ViewportPresenter(device))))[device.Handle].Value
                let target = new PresentTarget(frame.ColorFormats.First, frame.ColorFormats.Second, frame.DepthFormat, frame.StencilFormat, frame.SampleCount, Blend: true)
                select active.MapM(picture => Placed(args, view, picture, (encoder, queue, presenter, target), frame.RequiresCompleteDraw || FrameStage.Completes(args.Display)))
                    .Map(grids => view is null || FrameStage.Completes(args.Display)
                        ? unit
                        : Publish(view.RuntimeSerialNumber, stage, grids.Choose(static grid => grid).Last))).IfNone(unitIO);

        private readonly Atom<HashMap<(uint View, FrameStage Stage), ToneField.Grid>> _grids = Atom(HashMap<(uint, FrameStage), ToneField.Grid>());

        private Unit Publish(uint serial, FrameStage stage, Option<ToneField.Grid> grid) {
            HashMap<(uint View, FrameStage Stage), ToneField.Grid> current = _grids.Swap(held => grid.Match(
                Some: value => held.AddOrUpdate((serial, stage), value),
                None: () => held.Remove((serial, stage))));
            Option<ToneField.Grid> top = current.Find((serial, FrameStage.Overlay)) | current.Find((serial, FrameStage.AfterObjects));
            return tones.Value.Find(serial) == top ? unit : ignore(tones.Swap(held => top.Match(
                Some: value => held.AddOrUpdate(serial, value), None: () => held.Remove(serial))));
        }

        private IO<Option<ToneField.Grid>> Placed(DrawEventArgs args, RhinoView? view, CameraPicture picture,
            (IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter, PresentTarget Target) pass, bool complete)
            => (view is null || FrameStage.Completes(args.Display) ? IO.pure(picture) : Eased((view.RuntimeSerialNumber, picture.Identity), picture, view))
                .Bind(drawn => Drawn(args, view, picture, drawn, pass, complete));

        private IO<Option<ToneField.Grid>> Drawn(DrawEventArgs args, RhinoView? view, CameraPicture picture, CameraPicture drawn,
            (IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter, PresentTarget Target) pass, bool complete) {
            SKRect bounds = Bounds(args.Viewport, drawn.Outline);
            Size pixels = args.Display.FrameSize;
            Size port = args.Viewport.Bounds.Size;
            if (!(bounds.Width > 0 && bounds.Height > 0 && port.Width > 0 && port.Height > 0)) return IO.pure(Option<ToneField.Grid>.None);
            SKRect sheet = Bounds(args.Viewport, toSeq(picture.Camera.Sheet.ToPolyline()));
            float x = (float)pixels.Width / port.Width;
            float y = (float)pixels.Height / port.Height;
            RectangleF area = new(sheet.Left * x, sheet.Top * y, sheet.Width * x, sheet.Height * y);
            Size size = picture.Projection is PictureProjection.Matched ? Size.Ceiling(area.Size) : picture.Camera.Pixels;
            IO<Option<ToneField.Grid>> Present(CameraFrame frame, Option<TextureLease> depth)
                => IO.lift(drawn.Presented(args.Viewport, pixels, area, pass, frame.Texture, depth))
                    .Map(_ => frame.Tones.Map(grid => grid with { Bounds = bounds }));
            if (view is null || FrameStage.Completes(args.Display))
                return picture.Loaded(size).Bind(row => Present(row.Frame, row.Depth));
            (uint View, object Id) key = (view.RuntimeSerialNumber, picture.Identity);
            return Started(key, picture, size, view, complete).Bind(_ => _shown.Value.Find(key).Match(
                Some: shown => Present(shown.Value.Frame, shown.Value.Depth),
                None: static () => IO.pure(Option<ToneField.Grid>.None)));
        }

        private IO<CameraPicture> Eased((uint View, object Id) key, CameraPicture picture, RhinoView view)
            => picture.Transition.Match(
                Some: transition => from now in IO.lift(() => NodaTime.Duration.FromTimeSpan(transition.Clock.GetElapsedTime(0L)))
                                    let target = picture.Clip.IfNone(s_whole)
                                    from morph in _clips.SwapIO(held => held.AddOrUpdate(key, held.Find(key)
                                        .Map(prior => prior.Retargeted(target, now, transition.Curve))
                                        .IfNone(() => new Rasm.UI.Mounting.Morph<UnitRect>(target, target, now, transition.Curve)))).Map(held => held[key])
                                    from requested in unless(morph.Settled(now), MainLoop.Post(IO.lift(view.RedrawOverlays))).As()
                                    select picture with { Clip = Some(morph.At(now)) },
                None: () => IO.pure(picture));

        private IO<Unit> Started((uint View, object Id) key, CameraPicture picture, Size size, RhinoView view, bool complete) {
            (object Content, Size Size, PictureProjection Projection) request = (picture.Content, size, picture.Projection);
            if (_running.Value.Find(key).Exists(run => run.Value.Equals(request))
                && (!complete || _shown.Value.Find(key).Exists(row => row.Value.Content.Equals(picture.Content) && row.Value.Size == size)))
                return unitIO;
            IO<Unit> draw = Scopes.Replace(_shown, key, picture.Loaded(size)).Scoped(scope.Resources).Map(static _ => unit);
            IO<Unit> redraw = IO.lift(() => {
                if (picture.Projection is PictureProjection.Matched) view.RedrawOverlays();
                else view.Redraw();
            }).OnMainThread;
            return Scopes.Replace(_running, key, complete ? draw.Map(_ => request) : Scopes.Forked(draw >> redraw).Map(_ => request))
                .Scoped(Some(scope)).Map(static _ => unit);
        }
    }

    [SupportedOSPlatform("macos")]
    private IO<(object Content, Size Size, CameraFrame Frame, Option<TextureLease> Depth)> Loaded(Size size)
        => from frame in Scopes.Acquired(Render(size), static held => MainLoop.Post(IO.lift(held.Dispose)))
           from depth in Projection is PictureProjection.Worn worn
               ? Scopes.Acquired(worn.Depth.Traverse(static load => load()).As().Catch(static _ => IO.pure(Option<TextureLease>.None)).As())
               : IO.pure(Option<TextureLease>.None)
           select (Content, size, frame, depth);

    [SupportedOSPlatform("macos")]
    private Fin<Unit> Presented(RhinoViewport viewport, Size pixels, RectangleF area,
        (IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter, PresentTarget Target) pass, TextureLease texture, Option<TextureLease> depth) {
        IMTLTexture source = texture.Reading(pass.Queue);
        return Projection switch {
            PictureProjection.Matched => Matched(),
            PictureProjection.Standing => Projected(None),
            PictureProjection.Worn worn => Projected(Some(worn)),
        };

        Fin<Unit> Matched() {
            pass.Encoder.SetViewport(new MTLViewport(area.X, area.Y, area.Width, area.Height, 0d, 1d));
            try {
                return pass.Presenter.Draw(pass.Encoder, pass.Target, source, Opacity, halfPlane: Side.Map(static edge => new HalfPlane(edge, LineSide.Left)), clip: Clip);
            } finally {
                pass.Encoder.SetViewport(new MTLViewport(0d, 0d, pixels.Width, pixels.Height, 0d, 1d));
            }
        }

        Fin<Unit> Projected(Option<PictureProjection.Worn> worn) {
            double scale = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters);
            Transform clip = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Clip) * Transform.Scale(Point3d.Origin, 1d / scale);
            Transform metal = Transform.Identity;
            metal.M22 = -0.5d;
            metal.M23 = 0.5d;
            Matrix4x4 matrix = MemoryMarshal.Cast<float, Matrix4x4>((metal * clip).ToFloatArray(rowDominant: false))[0];
            float distance = (float)(-Camera.Pose.Frame.DistanceTo(Camera.Pose.Target) * scale);
            (int width, int height, float jump, float fallback) = worn
                .Map(static held => (held.GridWidth, held.GridHeight, held.JumpThreshold, held.FallbackOpacity)).IfNone((1, 1, 0f, 1f));
            return Camera.Imaging.Bind(camera => pass.Presenter.DrawProjected(pass.Encoder, pass.Target, source, depth.Map(lease => lease.Reading(pass.Queue)),
                new ProjectedFrame(matrix, camera, distance, width, height, jump), Opacity * (depth.IsNone ? fallback : 1f)));
        }
    }
}
