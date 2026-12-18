using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Metal;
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
    public Option<SKColorSpace> ColorSpace { get; init; }

    public void Dispose() => Texture.Dispose();
}

internal sealed record CameraSample(Option<ToneField.Grid> Tones) {
    internal Option<(TextureLease Texture, SKColorSpace ColorSpace, SKRect Frame)> Surface { get; init; }
}

public closed record PictureProjection {
    public sealed record Matched(Option<Guid> Viewport = default) : PictureProjection;
    public sealed record Screen(uint View) : PictureProjection;
    public sealed record Standing : PictureProjection;
    public sealed record Worn(IO<Option<TextureLease>> Depth, float FallbackOpacity, int GridWidth, int GridHeight, float JumpThreshold) : PictureProjection;
}

public sealed record CameraPicture(CameraView Camera, object Identity, object Content, Func<Size, IO<CameraFrame>> Render) : Primitive {
    private static readonly UnitRect s_whole = new(UnitPoint.Start, UnitPoint.BottomTrailing);

    public PictureProjection Projection { get; init; } = new PictureProjection.Matched();
    public Option<object> PreviewGroup { get; init; }
    public Option<UnitLine> Side { get; init; }
    public Option<UnitRect> Clip { get; init; }
    public Option<(TimeProvider Clock, Rasm.UI.Styling.TimingCurve Curve)> Transition { get; init; }
    public float Opacity { get; init; } = 1f;

    // --- [PLACEMENT]

    internal bool Stands(RhinoViewport viewport, Tolerances tolerances) {
        using ViewportInfo current = new(viewport);
        return CameraPose.Of(current).Map(pose => Camera.Pose.Matches(pose, tolerances)).IfFail(alternative: false);
    }

    internal Seq<Point3d> Outline {
        get {
            Rectangle3d sheet = Camera.Sheet;
            (UnitPoint low, UnitPoint high) = Clip.IfNone(s_whole);
            Vector2 a = low.Vector;
            Vector2 b = high.Vector;
            Seq<Vector2> corners = [a, new(b.X, a.Y), b, new(a.X, b.Y)];
            return Projection is PictureProjection.Screen || a.X >= b.X || a.Y >= b.Y ? [] : Side.Map(edge => Clipped(corners, edge)).IfNone(corners)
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

    private sealed record Request(object Content, Size Size, Option<IO<Option<TextureLease>>> Depth, Option<object> PreviewGroup) {
        internal bool Matches(Request other) => Size == other.Size && SharesContent(other);
        internal bool SharesContent(Request other) => Equals(Content, other.Content) && Depth == other.Depth;
        internal bool SharesPreview(Request other) => PreviewGroup.IsSome && PreviewGroup == other.PreviewGroup && Depth == other.Depth;
    }

    private sealed record Attempt(Request Request, bool AllowsPreview) {
        internal Atom<bool> Pending { get; } = Atom(value: true);
    }

    [SupportedOSPlatform("macos")]
    private sealed record Resident(Request Request, Func<IMTLCommandQueue, IO<(CameraFrame Frame, Option<TextureLease> Depth)>> Read);

    internal static IO<Atom<HashMap<uint, CameraSample>>> Shown(Atom<Seq<CameraPicture>> pictures, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? from scope in IO.env
              from tolerances in Tolerances.Read(document)
              from samples in Scopes.Acquired(atomIO(HashMap<uint, CameraSample>()), static held => held.SwapIO(static _ => []).Map(unit))
              from enabled in new Display(pictures, document, samples, tolerances, scope).Enabled
              select samples
            : pictures.ValueIO.Bind(static held => held.IsEmpty
                ? atomIO(HashMap<uint, CameraSample>())
                : IO.fail<Atom<HashMap<uint, CameraSample>>>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));

    [SupportedOSPlatform("macos")]
    private sealed class Display(
        Atom<Seq<CameraPicture>> pictures, RhinoDoc document, Atom<HashMap<uint, CameraSample>> samples, Tolerances tolerances, EnvIO scope) {
        private readonly Ref<HashMap<(uint View, object Id), Owned<Resident>>> _shown = Ref(HashMap<(uint, object), Owned<Resident>>());
        private readonly Ref<HashMap<(uint View, object Id), Owned<Attempt>>> _running = Ref(HashMap<(uint, object), Owned<Attempt>>());
        private readonly Atom<HashMap<nint, ViewportPresenter>> _presenters = Atom(HashMap<nint, ViewportPresenter>());
        private readonly Atom<HashMap<(uint View, object Id), Rasm.UI.Mounting.Morph<UnitRect>>> _clips = Atom(HashMap<(uint, object), Rasm.UI.Mounting.Morph<UnitRect>>());

        internal IO<Unit> Enabled
            => new ViewConduit(
                new ConduitChannel.Drawn(FrameStage.Overlay, args => Draw(args, FrameStage.Overlay)),
                new ConduitChannel.Drawn(FrameStage.AfterObjects, args => Draw(args, FrameStage.AfterObjects)),
                new ConduitChannel.Drawn(FrameStage.Foreground, args => Draw(args, FrameStage.Foreground))).Enable(new Redraw.Overlays())
                >> HostEvent.Of(pictures).Within(current => Trim(key => !current.Exists(picture => picture.Identity.Equals(key.Id))))
                >> HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
                    .Within(args => Trim(key => key.View == args.View.RuntimeSerialNumber));

        private IO<Unit> Trim(Func<(uint View, object Id), bool> removed)
            => from cleared in (toSeq(_running.Value.Keys) + toSeq(_shown.Value.Keys)).Distinct().Filter(removed)
                   .MapM(key => _running.Exchange(held => held.Remove(key)).Bind(prior => Retire(prior.Find(key))) >> Scopes.Clear(_shown, key))
               from eased in _clips.SwapIO(held => held.Filter((key, _) => !removed(key)))
               let alive = toHashSet(toSeq(_shown.Value.Keys).Map(static key => key.View))
               from pruned in _sampled.SwapIO(held => held.Filter((key, _) => alive.Contains(key.View)))
               from trimmed in samples.SwapIO(held => held.Filter((key, _) => alive.Contains(key)))
               select unit;

        private void Draw(DrawEventArgs args, FrameStage stage)
            => _ = (args.Viewport.ParentView, FrameStage.Completes(args.Display)) switch {
                (null, false) => unit,
                (_, true) when stage == FrameStage.Overlay => unit,
                (_, false) when stage == FrameStage.Foreground => unit,
                (var view, var output) when (args.RhinoDoc ?? view?.Document)?.RuntimeSerialNumber == document.RuntimeSerialNumber =>
                    pictures.Value.Filter(static picture => picture.Opacity > 0f).Filter(picture => picture.Projection switch {
                        PictureProjection.Matched matched => stage != FrameStage.AfterObjects && matched.Viewport.ForAll(id => id == args.Viewport.Id)
                            && picture.Stands(args.Viewport, tolerances),
                        PictureProjection.Screen screen => stage == FrameStage.Overlay && view?.RuntimeSerialNumber == screen.View,
                        PictureProjection.Standing or PictureProjection.Worn => stage == FrameStage.AfterObjects,
                    }).Strict() switch {
                        [] when !output && view is not null => Publish(view.RuntimeSerialNumber, stage, None),
                        [] => unit,
                        var active => ignore(Session.Run(MetalFrame.Read(args.Display, tolerances.Absolute).Bind(frame => Paint(args, frame, view, active, stage)).Bracket())),
                    },
                _ => unit,
            };

        private IO<Unit> Paint(DrawEventArgs args, MetalFrame frame, RhinoView? view, Seq<CameraPicture> active, FrameStage stage)
            => stage == FrameStage.Foreground && frame.Print.IsNone && !args.Display.IsInViewCapture
                ? unitIO
                : (from encoder in frame.Encoder
                   from device in frame.Device
                   from queue in frame.Queue
                   let handle = (nint)device.Handle
                   select from presenter in _presenters.Value.Find(handle).Match(
                              Some: IO.pure,
                              None: () => Scopes.Owned(Scopes.Acquired(Calls.Of(() => Runtime.GetINativeObject<IMTLDevice>(handle, owns: false)))
                                  .Bind(retained => use(() => new ViewportPresenter(retained)))).Scoped(Some(scope)).Bind(held => _presenters.SwapIO(cache => cache.TryAdd(handle, held.Value))
                                      .Bind(cache => ReferenceEquals(cache[handle], held.Value) ? IO.pure(held.Value) : held.Release.Map(_ => cache[handle]))))
                          let pass = new Pass(frame, encoder, queue, presenter)
                          from shown in active.MapM(picture => Placed(args, view, picture, pass, frame.RequiresCompleteDraw || FrameStage.Completes(args.Display),
                              single: active.Count is 1))
                          select view is null || FrameStage.Completes(args.Display)
                              ? unit
                              : Publish(view.RuntimeSerialNumber, stage, shown.Somes().Last)).IfFail(unitIO);

        private readonly Atom<HashMap<(uint View, FrameStage Stage), CameraSample>> _sampled = Atom(HashMap<(uint, FrameStage), CameraSample>());

        private Unit Publish(uint serial, FrameStage stage, Option<CameraSample> sample) {
            HashMap<(uint View, FrameStage Stage), CameraSample> current = _sampled.Swap(held => sample.Match(
                Some: value => held.AddOrUpdate((serial, stage), value),
                None: () => held.Remove((serial, stage))));
            Option<CameraSample> top = current.Find((serial, FrameStage.Overlay)) | current.Find((serial, FrameStage.AfterObjects));
            return samples.Value.Find(serial) == top ? unit : ignore(samples.Swap(held => top.Match(
                Some: value => held.AddOrUpdate(serial, value), None: () => held.Remove(serial))));
        }

        private IO<Option<CameraSample>> Placed(DrawEventArgs args, RhinoView? view, CameraPicture picture, Pass pass, bool complete, bool single)
            => from live in IO.lift(() => Optional(view).Filter(_ => !FrameStage.Completes(args.Display))
                   .Map(shown => (View: shown, Key: (View: shown.RuntimeSerialNumber, Id: picture.Identity))))
               from drawn in live.Match(Some: held => Eased(held.Key, picture, held.View), None: () => IO.pure(picture))
               let port = args.Viewport.Bounds.Size
               let screen = picture.Projection is PictureProjection.Screen
               let sheet = screen ? SKRect.Create(port.Width, port.Height).AspectFit(new SKSize(picture.Camera.Pixels.Width, picture.Camera.Pixels.Height))
                   : Bounds(args.Viewport, toSeq(picture.Camera.Sheet.ToPolyline()))
               let bounds = screen ? sheet : Bounds(args.Viewport, drawn.Outline)
               from sampled in (bounds, port) switch {
                   ( { Width: > 0, Height: > 0 }, { Width: > 0, Height: > 0 }) =>
                       from pixels in IO.lift(() => args.Display.FrameSize)
                       let x = (float)pixels.Width / port.Width
                       let y = (float)pixels.Height / port.Height
                       let area = new RectangleF(sheet.Left * x, sheet.Top * y, sheet.Width * x, sheet.Height * y)
                       let size = picture.Projection is PictureProjection.Matched or PictureProjection.Screen ? Size.Ceiling(area.Size) : picture.Camera.Pixels
                       let request = new Request(picture.Content, size,
                           picture.Projection is PictureProjection.Worn worn ? Some(worn.Depth) : None, picture.PreviewGroup)
                       from loaded in live.Match(
                           Some: held => Resolved(held.Key, picture, request, held.View, complete),
                           None: () => picture.Loaded(request).Map(Some))
                       let surface = single && drawn is { Projection: PictureProjection.Matched, Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true }
                           ? Some(SKRect.Create(sheet.Left / port.Width, sheet.Top / port.Height, sheet.Width / port.Width, sheet.Height / port.Height))
                           : None
                       from visible in loaded.Traverse(row => Sampled(args, drawn, (pixels, area, bounds, surface), pass, row.Read)).As()
                       select visible.Filter(static held => held.Tones.IsSome || held.Surface.IsSome),
                   _ => IO.pure(Option<CameraSample>.None),
               }
               select sampled;

        private static IO<CameraSample> Sampled(DrawEventArgs args, CameraPicture drawn,
            (Size Pixels, RectangleF Area, SKRect Bounds, Option<SKRect> Surface) placed, Pass pass,
            Func<IMTLCommandQueue, IO<(CameraFrame Frame, Option<TextureLease> Depth)>> read)
            => from sample in read(pass.Queue)
               from painted in IO.lift(drawn.Presented(args.Viewport, placed.Pixels, placed.Area, pass, sample.Frame.Texture.Texture, sample.Depth.Map(static held => held.Texture)))
               select new CameraSample(sample.Frame.Tones.Map(field => field with { Bounds = placed.Bounds })) {
                   Surface = from frame in placed.Surface
                             from colors in sample.Frame.ColorSpace
                             select (sample.Frame.Texture, colors, frame),
               };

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

        private IO<Option<Resident>> Resolved((uint View, object Id) key, CameraPicture picture, Request request, RhinoView view, bool complete)
            => from active in IO.lift(() => _running.Value.Find(key).Map(static held => held.Value))
               let prior = active.Filter(held => held.Request.Matches(request))
               from shown in IO.lift(() => _shown.Value.Find(key).Map(static held => held.Value))
               let ready = shown.Exists(held => held.Request.Matches(request)) && (active.IsNone || prior.IsSome)
               let pending = prior.Exists(static held => held.Pending.Value)
               from attempt in ready || (!complete && pending)
                   ? IO.pure(prior)
                   : Began(key, picture, new Attempt(request, prior.IsNone), view, complete).Map(Some)
               select _shown.Value.Find(key).Map(static held => held.Value).Filter(held => complete
                   ? held.Request.Matches(request)
                   : held.Request.SharesContent(request) || attempt.Exists(started => started.AllowsPreview && started.Pending.Value
                       && held.Request.SharesPreview(request)));

        private IO<Attempt> Began((uint View, object Id) key, CameraPicture picture, Attempt attempt, RhinoView view, bool complete)
            => (from current in Scopes.Owned(IO.pure(attempt))
                from prior in _running.Exchange(held => held.AddOrUpdate(key, current))
                from released in Retire(prior.Find(key))
                let redraw = picture.Projection is PictureProjection.Matched or PictureProjection.Screen
                    ? IO.lift(view.RedrawOverlays) : IO.lift(view.Redraw)
                let refresh = IO.lift(() => Current(key, current)).Bind(active => when(active, redraw).As())
                let finish = attempt.Pending.SwapIO(static _ => false).Map(unit)
                let preview = attempt.AllowsPreview && _shown.Value.Find(key).Exists(held => held.Value.Request.SharesPreview(attempt.Request)
                    && !held.Value.Request.SharesContent(attempt.Request))
                let work = Installed(key, picture, current).Try().runFin.As().Ensuring(finish).Bind(result =>
                    (result is Fin<Unit>.Fail(var error) && !error.Is(Errors.Cancelled)
                        ? IO.lift(() => Session.Failed(error, nameof(CameraPicture))) : unitIO)
                    >> when(!complete && (result.IsSucc || preview), MainLoop.Post(refresh)).As())
                from loaded in complete ? work : Scopes.Forked(work).Scoped(Some(current.Scope)).Map(unit)
                select attempt).Scoped(Some(scope));

        private static IO<Unit> Retire(Option<Owned<Attempt>> prior)
            => IO.lift(() => prior.Iter(static held => ignore(Session.StartAsync(held.Release, nameof(CameraPicture)))));

        private bool Current((uint View, object Id) key, Owned<Attempt> attempt)
            => _running.Value.Find(key).Exists(held => ReferenceEquals(held, attempt));

        private IO<Unit> Installed((uint View, object Id) key, CameraPicture picture, Owned<Attempt> attempt)
            => (from fresh in Scopes.Owned(picture.Loaded(attempt.Value.Request)).Scoped(scope.Resources)
                from retired in atomicIO(() => Current(key, attempt)
                    ? (Prior: _shown.Value.Find(key), Next: _shown.Swap(held => held.AddOrUpdate(key, fresh))).Prior
                    : Some(fresh))
                from released in retired.Traverse(static held => held.Release).As()
                select unit).Uninterrupted;
    }

    [SupportedOSPlatform("macos")]
    private sealed record Pass(MetalFrame Frame, IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter) {
        internal PresentTarget Target => new(Frame.ColorFormats.First, Frame.ColorFormats.Second, Frame.DepthFormat, Frame.StencilFormat, Frame.SampleCount, Blend: true);
    }

    [SupportedOSPlatform("macos")]
    private IO<Resident> Loaded(Request request)
        => from queues in atomIO(HashMap<nint, IMTLCommandQueue>())
           from resources in Scopes.Acquired(Resources.NewIO(parent: null), held => MainLoop.Post(
               Calls.Each(toSeq(queues.Value.Values).Map(static queue => use(Calls.Of(() => queue.CommandBuffer()))
                   .Bind(PassEncoder.Completed).Bracket())).Map(unit).Ensuring(held.DisposeIO())))
           from frame in Scopes.Acquired(Render(request.Size)).Scoped(resources)
           from depth in request.Depth.Match(
               Some: read => Scopes.Acquired(read.Catch(static _ => IO.pure(Option<TextureLease>.None)).As()).Scoped(resources),
               None: static () => IO.pure(Option<TextureLease>.None))
           let sample = (Frame: frame, Depth: depth)
           select new Resident(request, queue => unless(queues.Value.ContainsKey(queue.Handle),
               Scopes.Acquired(Calls.Of(() => Runtime.GetINativeObject<IMTLCommandQueue>(queue.Handle, owns: false))).Scoped(resources)
                   .Bind(held => queues.SwapIO(rows => rows.TryAdd(held.Handle, held))).Map(unit)).As().Map(_ => sample));

    [SupportedOSPlatform("macos")]
    private Fin<Unit> Presented(RhinoViewport viewport, Size pixels, RectangleF area,
        Pass pass, IMTLTexture source, Option<IMTLTexture> depth) {
        return Projection switch {
            PictureProjection.Matched or PictureProjection.Screen => Flat(),
            PictureProjection.Standing => Projected(None, depth),
            PictureProjection.Worn worn => Projected(Some(worn), depth),
        };

        Fin<Unit> Flat() {
            pass.Encoder.SetViewport(new MTLViewport(area.X, area.Y, area.Width, area.Height, 0d, 1d));
            try {
                return pass.Presenter.Draw(pass.Encoder, pass.Target, source, Opacity, halfPlane: Side.Map(static edge => new HalfPlane(edge, LineSide.Left)), clip: Clip);
            } finally {
                pass.Encoder.SetViewport(new MTLViewport(0d, 0d, pixels.Width, pixels.Height, 0d, 1d));
            }
        }

        Fin<Unit> Projected(Option<PictureProjection.Worn> worn, Option<IMTLTexture> depth) {
            double scale = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters);
            Transform clip = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Clip) * Transform.Scale(Point3d.Origin, 1d / scale);
            Transform metal = Transform.Identity;
            metal.M22 = -0.5d;
            metal.M23 = 0.5d;
            Matrix4x4 matrix = MemoryMarshal.Cast<float, Matrix4x4>((metal * clip).ToFloatArray(rowDominant: false))[0];
            float distance = (float)(-Camera.Pose.Frame.DistanceTo(Camera.Pose.Target) * scale);
            (int width, int height, float jump, float fallback) = worn
                .Map(static held => (held.GridWidth, held.GridHeight, held.JumpThreshold, held.FallbackOpacity)).IfNone((1, 1, 0f, 1f));
            Fin<ProjectedFrame> projection = Camera.Imaging.Map(camera => new ProjectedFrame(matrix, camera, distance, width, height, jump));
            return projection is Fin<ProjectedFrame>.Succ(var projected)
                ? pass.Presenter.DrawProjected(pass.Encoder, pass.Target, source, depth, projected, Opacity * (depth.IsNone ? fallback : 1f))
                : projection.Map(static _ => unit);
        }
    }
}
