using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Color;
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
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraFrame(TextureLease Texture) : IDisposable {
    public Option<ToneField.Grid> Tones { get; init; }
    public Option<SKColorSpace> ColorSpace { get; init; }

    public void Dispose() => Texture.Dispose();
}

internal sealed record CameraSample(Guid Viewport, CameraPicture.FrameKey Source, Option<ToneField.Grid> Tones) {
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
    public Option<object> FrameGroup { get; init; }
    public Option<(string Loading, string Failed)> Unavailable { get; init; }
    public Option<UnitLine> Side { get; init; }
    public Option<UnitRect> Clip { get; init; }
    public Option<(TimeProvider Clock, Rasm.UI.Styling.TimingCurve Curve)> Transition { get; init; }
    public float Opacity { get; init; } = 1f;

    internal readonly record struct FrameKey(CameraView Camera, PictureProjection Projection, Option<object> Group, object Identity, object Content);

    internal FrameKey Frame => new(Camera, Projection, FrameGroup, Identity, Content);

    internal bool AwaitingAdoption { get; init; }

    internal CameraPicture In(Option<Guid> viewport)
        => viewport.IsSome && Projection is PictureProjection.Matched { Viewport.IsNone: true }
            ? this with { Projection = new PictureProjection.Matched(viewport) } : this;

    internal bool SamePlacement(CameraPicture other)
        => Frame == other.Frame && Opacity == other.Opacity && Clip == other.Clip && Side == other.Side
            && Transition == other.Transition && AwaitingAdoption == other.AwaitingAdoption && Unavailable == other.Unavailable;

    internal CameraPicture Adopted(HashMap<FrameKey, bool> readiness)
        => Waiting(readiness) ? this with { AwaitingAdoption = true } : this;

    private bool Waiting(HashMap<FrameKey, bool> readiness) => Unavailable.IsSome && !readiness.Find(Frame).Exists(identity);

    internal static Seq<WidgetPart> WithPlaceholders(WidgetPart part, HashMap<FrameKey, bool> readiness)
        => part.Primitives.Exists(static primitive => primitive is CameraPicture { Unavailable.IsSome: true })
            ? (Seq(part with { Primitives = part.Primitives.Filter(primitive => primitive is not CameraPicture picture || !picture.In(part.Viewport).Waiting(readiness)) })
                + part.Primitives.Choose(static primitive => Optional(primitive as CameraPicture)).Map(picture => picture.In(part.Viewport))
                .Choose(picture => from words in picture.Unavailable.Filter(_ => picture.Waiting(readiness))
                                   from fallback in picture.Placeholder(readiness.ContainsKey(picture.Frame) ? words.Failed : words.Loading, part.Viewport)
                                   select fallback))
                .Filter(static held => !held.Primitives.IsEmpty)
            : Seq(part);

    private Option<WidgetPart> Placeholder(string label, Option<Guid> viewport)
        => Outline is { Count: >= 3 } corners
            ? Some(new WidgetPart(new Primitive.Path(corners.Map(static point => (ScalarPoint)point)) { Closed = true },
                new Primitive.Label(label, Point3d.Origin + corners.Fold(Vector3d.Zero, static (sum, point) => sum + (point - Point3d.Origin)) / corners.Count)) {
                Viewport = Projection is PictureProjection.Matched matched ? matched.Viewport | viewport : viewport,
                Role = WidgetRole.Content,
                Style = new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.94d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always },
            })
            : None;

    // --- [PLACEMENT]

    private static Option<CameraPose> Viewed(RhinoViewport viewport) {
        using ViewportInfo current = new(viewport);
        return CameraPose.Of(current).ToOption();
    }

    internal Seq<Point3d> Outline {
        get {
            (UnitPoint low, UnitPoint high) = Clip.IfNone(s_whole);
            Vector2 a = low.Vector;
            Vector2 b = high.Vector;
            return (Projection, Side) switch {
                (PictureProjection.Screen, _) => [],
                _ when !(Opacity > 0f) || a.X >= b.X || a.Y >= b.Y => [],
                (_, { IsNone: true }) when Clip.IsNone => Corners(Camera.Sheet),
                _ => Cut(Camera.Sheet, [a, new(b.X, a.Y), b, new(a.X, b.Y)], Side),
            };
        }
    }

    private static Seq<Point3d> Corners(Rectangle3d sheet) => [sheet.Corner(3), sheet.Corner(2), sheet.Corner(1), sheet.Corner(0)];

    private static Seq<Point3d> Cut(Rectangle3d sheet, Seq<Vector2> corners, Option<UnitLine> side)
        => side.Map(edge => Clipped(corners, edge)).IfNone(corners).Map(uv => sheet.PointAt(uv.X, 1d - uv.Y)).Distinct().Strict();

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
        SKRect bounds = points.Map(viewport.WorldToClient).Filter(static point => point.IsValid)
            .Fold(new SKRect(float.PositiveInfinity, float.PositiveInfinity, float.NegativeInfinity, float.NegativeInfinity),
                static (held, point) => new SKRect(float.Min(held.Left, (float)point.X), float.Min(held.Top, (float)point.Y),
                    float.Max(held.Right, (float)point.X), float.Max(held.Bottom, (float)point.Y)));
        return bounds is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity } ? bounds : SKRect.Empty;
    }

    private static Size DrawableSize(RectangleF area, Size pixels) {
        float share = float.Min(1f, float.Min(pixels.Width / area.Width, pixels.Height / area.Height));
        return new(int.Max(1, int.CreateSaturating(float.Ceiling(area.Width * share))), int.Max(1, int.CreateSaturating(float.Ceiling(area.Height * share))));
    }

    // --- [SHOWING]

    private readonly record struct Group(bool Grouped, object Id, CameraView Camera, PictureProjection Projection);

    private Group Slot => new(FrameGroup.IsSome, FrameGroup.IfNone(Identity), Camera, Projection);

    private sealed record Request(Seq<FrameKey> Content, Size Size, nint Device, Option<IO<Option<TextureLease>>> Depth) {
        internal bool SharesTarget(Request other) => Device == other.Device && Depth == other.Depth;
        internal bool SharesContent(Request other) => Content == other.Content && SharesTarget(other);
    }

    private readonly record struct SlotKey(uint View, Guid Viewport, nint Device, Group Group);

    [SupportedOSPlatform("macos")]
    private sealed record Resident(Request Request, Resources Resources, Option<TextureLease> Depth, Func<IMTLCommandQueue, IO<Unit>> Observe) {
        internal Atom<HashMap<FrameKey, Option<CameraFrame>>> Frames { get; } = Atom(HashMap<FrameKey, Option<CameraFrame>>());
        internal Ref<bool> Refreshing { get; } = Ref(false);
    }

    internal static IO<Atom<HashMap<uint, CameraSample>>> Shown(Atom<Seq<CameraPicture>> pictures, Atom<HashMap<FrameKey, bool>> ready, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? from scope in IO.env
              from tolerances in Tolerances.Read(document)
              from samples in Scopes.Acquired(atomIO(HashMap<uint, CameraSample>()), static held => held.SwapIO(static _ => []).Map(unit))
              from enabled in new Display(pictures, ready, document, samples, tolerances, scope).Enabled
              select samples
            : pictures.ValueIO.Bind(static held => held.IsEmpty
                ? atomIO(HashMap<uint, CameraSample>())
                : IO.fail<Atom<HashMap<uint, CameraSample>>>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));

    [SupportedOSPlatform("macos")]
    private sealed class Display(
        Atom<Seq<CameraPicture>> pictures, Atom<HashMap<FrameKey, bool>> ready, RhinoDoc document, Atom<HashMap<uint, CameraSample>> samples, Tolerances tolerances, EnvIO scope) {
        private readonly Ref<HashMap<SlotKey, Owned<Resident>>> _shown = Ref(HashMap<SlotKey, Owned<Resident>>());
        private readonly Ref<HashMap<SlotKey, Owned<Request>>> _running = Ref(HashMap<SlotKey, Owned<Request>>());
        private readonly Atom<HashMap<SlotKey, Owned<Resident>>> _partial = Atom(HashMap<SlotKey, Owned<Resident>>());
        private readonly Atom<HashMap<nint, ViewportPresenter>> _presenters = Atom(HashMap<nint, ViewportPresenter>());
        private readonly Atom<HashMap<(uint View, object Id), Rasm.UI.Mounting.Morph<UnitRect>>> _clips = Atom(HashMap<(uint, object), Rasm.UI.Mounting.Morph<UnitRect>>());

        internal IO<Unit> Enabled
            => new ViewConduit(
                new ConduitChannel.Drawn(FrameStage.Overlay, args => Draw(args, FrameStage.Overlay)),
                new ConduitChannel.Drawn(FrameStage.AfterObjects, args => Draw(args, FrameStage.AfterObjects)),
                new ConduitChannel.Drawn(FrameStage.Foreground, args => Draw(args, FrameStage.Foreground))).Enable(new Redraw.Overlays())
                >> HostEvent.Of(pictures).Within(_ => (from current in pictures.ValueIO
                                                       let groups = toHashSet(current.Map(static picture => picture.Slot))
                                                       from trimmed in Trim(key => !groups.Contains(key.Group), current)
                                                       select trimmed).OnMainThread)
                >> HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
                    .Within(args => Trim(key => key.View == args.View.RuntimeSerialNumber, pictures.Value).OnMainThread);

        private IO<Unit> Trim(Func<SlotKey, bool> removed, Seq<CameraPicture> current)
            => from cleared in (toSeq(_running.Value.Keys) + toSeq(_shown.Value.Keys)).Distinct().Filter(removed)
                   .MapM(key => _running.Exchange(held => held.Remove(key)).Bind(prior => Retire(prior.Find(key)))
                       >> _shown.Exchange(held => held.Remove(key)).Bind(prior => Retire(prior.Find(key))))
               from hidden in _partial.SwapIO(held => held.Filter((key, _) => !removed(key)))
               let alive = toHashSet(toSeq(_shown.Value.Keys).Map(static key => key.View))
               let identities = toHashSet(current.Map(static picture => picture.Identity))
               let keys = toHashSet(current.Map(static picture => picture.Frame))
               from eased in _clips.SwapIO(held => held.Filter((key, _) => alive.Contains(key.View) && identities.Contains(key.Id)))
               from forgotten in ready.SwapIO(held => held.Filter((key, _) => keys.Contains(key)))
               from pruned in _sampled.SwapIO(held => held.Filter((key, sample) => alive.Contains(key.View) && keys.Contains(sample.Source)))
               from trimmed in samples.SwapIO(held => held.Filter((key, sample) => alive.Contains(key) && keys.Contains(sample.Source)))
               select unit;

        private void Draw(DrawEventArgs args, FrameStage stage)
            => _ = (args.Viewport.ParentView, FrameStage.Completes(args.Display)) switch {
                (null, false) => unit,
                (_, true) when stage == FrameStage.Overlay => unit,
                (_, false) when stage == FrameStage.Foreground => unit,
                (var view, var output) when (args.RhinoDoc ?? view?.Document)?.RuntimeSerialNumber == document.RuntimeSerialNumber =>
                    Visible(args.Viewport, view, stage) switch {
                        [] when !output && view is not null && view.ActiveViewportID == args.Viewport.Id => Publish(view.RuntimeSerialNumber, stage, None),
                        [] => unit,
                        var active => ignore(Session.Run(MetalFrame.Read(args.Display, tolerances.Absolute).Bind(frame => Paint(args, frame, view, active, stage)).Bracket())),
                    },
                _ => unit,
            };

        private Seq<CameraPicture> Visible(RhinoViewport viewport, RhinoView? view, FrameStage stage) {
            Guid id = viewport.Id;
            uint? window = view?.RuntimeSerialNumber;
            Seq<CameraPicture> active = pictures.Value.Filter(picture => picture.Opacity > 0f && picture.Projection switch {
                PictureProjection.Matched matched => stage != FrameStage.AfterObjects && matched.Viewport.ForAll(target => target == id),
                PictureProjection.Screen screen => stage == FrameStage.Overlay && window == screen.View && view?.MainViewport.Id == id,
                PictureProjection.Standing or PictureProjection.Worn => stage == FrameStage.AfterObjects,
            }).Strict();
            return active.Exists(static picture => picture.Projection is PictureProjection.Matched) ? Matched(Viewed(viewport)) : active;

            Seq<CameraPicture> Matched(Option<CameraPose> pose)
                => active.Filter(picture => picture.Projection is not PictureProjection.Matched || pose.Exists(current => picture.Camera.Pose.Matches(current, tolerances))).Strict();
        }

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
                          let pass = new Pass(frame, encoder, queue, presenter, handle)
                          let batches = toSeq(active.GroupAdjacent(static picture => picture.Slot))
                          from shown in batches.MapM(batch => Placed(args, view, toSeq(batch).Strict(), pass, single: active.Count is 1))
                          select view is null || view.ActiveViewportID != args.Viewport.Id || FrameStage.Completes(args.Display)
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

        private IO<Option<CameraSample>> Placed(DrawEventArgs args, RhinoView? view, Seq<CameraPicture> batch, Pass pass, bool single)
            => from live in IO.lift(() => Optional(view).Filter(_ => !FrameStage.Completes(args.Display)))
               from drawn in live.Match(Some: held => batch.MapM(picture => Eased((held.RuntimeSerialNumber, picture.Identity), picture, held)), None: () => IO.pure(batch))
               let picture = drawn[0]
               let local = args.Viewport.Bounds
               let client = live.Map(static held => held.MainViewport.Bounds.Size).IfNone(local.Size)
               let origin = live.Exists(held => held.MainViewport.Id != args.Viewport.Id) ? local.Location : System.Drawing.Point.Empty
               let port = local.Size
               let screen = picture.Projection is PictureProjection.Screen
               let drawable = SKRect.Create(port.Width, port.Height)
               let sheet = screen ? drawable.AspectFit(new SKSize(picture.Camera.Pixels.Width, picture.Camera.Pixels.Height))
                   : Bounds(args.Viewport, Corners(picture.Camera.Sheet))
               let bounds = screen || batch.Count > 1 || picture is { Clip.IsNone: true, Side.IsNone: true }
                   ? sheet : Bounds(args.Viewport, picture.Outline)
               from sampled in (bounds, client) switch {
                   ( { Width: > 0, Height: > 0 }, { Width: > 0, Height: > 0 }) when drawable.IntersectsWith(bounds) =>
                       from pixels in IO.lift(() => args.Display.FrameSize)
                       let x = (float)pixels.Width / client.Width
                       let y = (float)pixels.Height / client.Height
                       let area = new RectangleF((origin.X + sheet.Left) * x, (origin.Y + sheet.Top) * y, sheet.Width * x, sheet.Height * y)
                       let region = new MTLViewport(origin.X * x, origin.Y * y, port.Width * x, port.Height * y, 0d, 1d)
                       let size = picture.Projection is PictureProjection.Matched or PictureProjection.Screen ? DrawableSize(area, pixels) : picture.Camera.Pixels
                       let request = new Request(batch.Map(static item => item.Frame).Strict(), size, pass.Device,
                           picture.Projection is PictureProjection.Worn worn ? Some(worn.Depth) : None)
                       from loaded in live.Match(
                           Some: held => Resolved(new SlotKey(held.RuntimeSerialNumber, args.Viewport.Id, pass.Device, picture.Slot), batch, request, held),
                           None: () => Opened(request).Bind(resident => Loaded(batch, resident, None, unitIO, unitIO).Map(_ => Some(resident))))
                       let surface = single && picture is { Projection: PictureProjection.Matched, Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true }
                           ? Some(SKRect.Create((origin.X + sheet.Left) / client.Width, (origin.Y + sheet.Top) / client.Height,
                               sheet.Width / client.Width, sheet.Height / client.Height))
                           : None
                       let located = SKRect.Create(bounds.Left + origin.X, bounds.Top + origin.Y, bounds.Width, bounds.Height)
                       from visible in loaded.Traverse(row => Sampled(args, drawn, (region, area, located, surface), pass, row, live.IsSome)).As()
                       from refreshed in live.Traverse(_ => loaded.Traverse(row => Status(batch, row)).As()).As()
                       select visible.Bind(identity),
                   _ => IO.pure(Option<CameraSample>.None),
               }
               select sampled;

        private static IO<Option<CameraSample>> Sampled(DrawEventArgs args, Seq<CameraPicture> drawn,
            (MTLViewport Region, RectangleF Area, SKRect Bounds, Option<SKRect> Surface) placed, Pass pass, Resident resident, bool adopted)
            => from frames in resident.Frames.ValueIO
               let visible = drawn.Filter(picture => !adopted || !picture.AwaitingAdoption)
                   .Choose(picture => frames.Find(picture.Frame).Bind(identity).Map(frame => (Picture: picture, Frame: frame))).Strict()
               from observed in when(!visible.IsEmpty, resident.Observe(pass.Queue)).As()
               from painted in visible.MapM(pair =>
                   from result in IO.lift(() => pair.Picture.Presented(args.Viewport, placed.Region, placed.Area, pass,
                       pair.Frame, resident.Depth.Map(static held => held.Texture))).Try().runFin.As()
                   from checkedFrame in result.Match(Succ: static _ => unitIO, Fail: error =>
                       IO.lift(() => Session.Failed(error, nameof(CameraPicture)))
                       >> resident.Frames.SwapIO(held => held.AddOrUpdate(pair.Picture.Frame, None)).Map(unit))
                   select result.ToOption().Map(_ => pair.Frame))
               select painted.Somes().Head.Filter(_ => drawn.Count is 1 && placed.Surface.IsSome).Map(frame => new CameraSample(args.Viewport.Id,
                   drawn[0].Frame, frame.Tones.Map(field => field with { Bounds = placed.Bounds })) {
                   Surface = from rect in placed.Surface
                             from colors in frame.ColorSpace
                             select (frame.Texture, colors, rect),
               }).Filter(static sample => sample.Tones.IsSome || sample.Surface.IsSome);

        private IO<CameraPicture> Eased((uint View, object Id) key, CameraPicture picture, RhinoView view)
            => picture.Transition.Match(
                Some: transition => from now in IO.lift(() => NodaTime.Duration.FromTimeSpan(transition.Clock.GetElapsedTime(0L)))
                                    let target = picture.Clip.IfNone(s_whole)
                                    from morph in _clips.SwapIO(held => held.AddOrUpdate(key, held.Find(key)
                                        .Map(prior => prior.Retargeted(target, now, transition.Curve))
                                        .IfNone(() => new Rasm.UI.Mounting.Morph<UnitRect>(target, target, now, transition.Curve)))).Map(held => held[key])
                                    from requested in unless(morph.Settled(now), MainLoop.Post(RedrawFor(view, picture.Projection))).As()
                                    select picture with { Clip = Some(morph.At(now)) },
                None: () => IO.pure(picture));

        private IO<Option<Resident>> Resolved(SlotKey key, Seq<CameraPicture> batch, Request request, RhinoView view)
            => from active in IO.lift(() => _running.Value.Find(key))
               from requested in unless(active.Exists(held => held.Value == request), Began(key, batch, request, view)).As()
               let previous = _shown.Value.Find(key).Map(static held => held.Value).Filter(held => held.Request.SharesTarget(request))
               let current = previous.Filter(held => held.Request.SharesContent(request))
                   | _partial.Value.Find(key).Map(static held => held.Value).Filter(held => held.Request == request)
                   | previous
               select current;

        private IO<Unit> Began(SlotKey key, Seq<CameraPicture> batch, Request request, RhinoView view)
            => (from current in Scopes.Owned(IO.pure(request))
                from prior in _running.Exchange(held => held.AddOrUpdate(key, current))
                from hidden in _partial.SwapIO(held => held.Remove(key))
                from released in Retire(prior.Find(key))
                let redraw = RedrawFor(view, batch[0].Projection)
                let work = Installed(key, batch, current, redraw)
                    | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))))
                from loaded in Scopes.Forked(work).Scoped(Some(current.Scope))
                select unit).Scoped(Some(scope));

        private static IO<Unit> RedrawFor(RhinoView view, PictureProjection projection)
            => projection is PictureProjection.Matched or PictureProjection.Screen ? IO.lift(view.RedrawOverlays) : IO.lift(view.Redraw);

        private static IO<Unit> Retire<T>(Option<Owned<T>> prior)
            => IO.lift(() => prior.Iter(static held => ignore(Session.StartAsync(held.Release, nameof(CameraPicture)))));

        private bool Current(SlotKey key, Owned<Request> attempt)
            => _running.Value.Find(key).Exists(held => ReferenceEquals(held, attempt));

        private IO<Unit> Installed(SlotKey key, Seq<CameraPicture> batch, Owned<Request> attempt, IO<Unit> redraw)
            => (from old in IO.lift(() => _shown.Value.Find(key).Map(static held => held.Value).Filter(held => held.Request.SharesTarget(attempt.Value)))
                from fresh in Scopes.Owned(Opened(attempt.Value)).Scoped(scope.Resources)
                let staged = MainLoop.Post(Progress(key, batch, attempt, fresh, redraw))
                let progress = old.Exists(held => held.Request.SharesContent(attempt.Value)) ? unitIO
                    : fresh.Value.Refreshing.Exchange(static _ => true).Bind(posted => unless(posted, staged).As())
                let current = IO.lift(() => Current(key, attempt) && pictures.Value.Exists(picture => picture.Slot == key.Group))
                    .Bind(wanted => wanted ? unitIO : IO.fail<Unit>(Errors.Cancelled))
                from loaded in Loaded(batch, fresh.Value, old, current, progress).Try().runFin.As()
                from adopted in MainLoop.Post(loaded.IsSucc ? Adopted(key, batch, attempt, fresh, redraw) : Discarded(key, fresh))
                from reported in IO.lift(loaded)
                select unit).Uninterrupted;

        private IO<Unit> Progress(SlotKey key, Seq<CameraPicture> batch, Owned<Request> attempt, Owned<Resident> fresh, IO<Unit> redraw)
            => (from freed in fresh.Value.Refreshing.Exchange(static _ => false)
                from current in IO.lift(() => Current(key, attempt))
                from staged in when(current, _partial.SwapIO(held => held.AddOrUpdate(key, fresh)).Map(unit) >> Status(batch, fresh.Value) >> redraw).As()
                select unit).OnMainThread;

        private IO<Unit> Discarded(SlotKey key, Owned<Resident> fresh)
            => _partial.SwapIO(held => held.Find(key).Exists(current => ReferenceEquals(current, fresh)) ? held.Remove(key) : held).Map(unit)
                >> Retire(Some(fresh));

        private IO<Unit> Adopted(SlotKey key, Seq<CameraPicture> batch, Owned<Request> attempt, Owned<Resident> fresh, IO<Unit> redraw)
            => IO.lift(() => Current(key, attempt)).Bind(current => current switch {
                true when batch.ForAll(picture => pictures.Value.Exists(defined => defined.Frame == picture.Frame)) =>
                    from prior in _shown.Exchange(held => held.AddOrUpdate(key, fresh))
                    from completed in _partial.SwapIO(held => held.Remove(key))
                    from released in Retire(prior.Find(key))
                    from updated in Status(batch, fresh.Value)
                    from drawn in redraw
                    select unit,
                true => _running.Exchange(held => held.Remove(key)).Bind(prior => Retire(prior.Find(key))) >> Discarded(key, fresh),
                false => Discarded(key, fresh),
            });

        private IO<Unit> Status(Seq<CameraPicture> batch, Resident resident)
            => from prior in ready.ValueIO
               let frames = resident.Frames.Value
               let status = batch.Filter(static picture => picture.Unavailable.IsSome)
                   .Choose(picture => frames.Find(picture.Frame).Map(found => (Key: picture.Frame, Ready: found.IsSome)))
                   .Fold(prior, static (held, frame) => held.AddOrUpdate(frame.Key, frame.Ready))
               from updated in when(status != prior, ready.SwapIO(_ => status).Map(unit)).As()
               select unit;
    }

    [SupportedOSPlatform("macos")]
    private sealed record Pass(MetalFrame Frame, IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter, nint Device) {
        internal PresentTarget Target => new(Frame.ColorFormats.First, Frame.ColorFormats.Second, Frame.DepthFormat, Frame.StencilFormat, Frame.SampleCount, Blend: true);
    }

    [SupportedOSPlatform("macos")]
    private static IO<Resident> Opened(Request request)
        => from queues in atomIO(HashMap<nint, IMTLCommandQueue>())
           from resources in Scopes.Acquired(Resources.NewIO(parent: null), held => MainLoop.Post(
               IO.lift(() => ignore(Session.StartAsync(Calls.Each(toSeq(queues.Value.Values).Map(static queue => use(Calls.Of(() => queue.CommandBuffer()))
                   .Bind(PassEncoder.Completed).Bracket())).Map(unit).Ensuring(held.DisposeIO()), nameof(CameraPicture))))))
           from depth in request.Depth.Match(
               Some: read => Scopes.Acquired(read.Catch(static _ => IO.pure(Option<TextureLease>.None)).As()).Scoped(resources),
               None: static () => IO.pure(Option<TextureLease>.None))
           select new Resident(request, resources, depth, queue => unless(queues.Value.ContainsKey(queue.Handle),
               Scopes.Acquired(Calls.Of(() => Runtime.GetINativeObject<IMTLCommandQueue>(queue.Handle, owns: false))).Scoped(resources)
                   .Bind(held => queues.SwapIO(rows => rows.TryAdd(held.Handle, held))).Map(unit)).As());

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Loaded(Seq<CameraPicture> batch, Resident resident, Option<Resident> prior, IO<Unit> current, IO<Unit> progress)
        => from cached in OptionalFrames(prior.Filter(held => held.Request.Size == resident.Request.Size), resident.Request.Content).Scoped(resident.Resources)
           from staged in resident.Frames.SwapIO(_ => cached)
           from loaded in toSeq(batch.DistinctBy(static picture => picture.Frame)).Filter(picture => !cached.ContainsKey(picture.Frame)).MapM(picture =>
            from wanted in current
            from frame in (Scopes.Acquired(IO.lift(() => picture.Render(resident.Request.Size)).Bind(identity)).Bind(fresh => IO.lift(() => {
                    IMTLTexture texture = fresh.Texture.Texture;
                    return Fault.Unless(texture.Device.Handle == resident.Request.Device && texture.TextureType is MTLTextureType.k2D && !texture.FramebufferOnly
                        && texture.StorageMode is not MTLStorageMode.Memoryless && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(MTLTextureUsage.ShaderRead)),
                        RhinoReason.Unsupported, fresh.Texture.Shape).Map(_ => fresh);
                })).Map(Some)
                | @catch(static error => !error.Is(Errors.Cancelled), error =>
                    from reported in IO.lift(() => Session.Failed(error, nameof(CameraPicture)))
                    from retained in Retained(prior, picture.Frame)
                    select retained)).Scoped(resident.Resources)
            from stored in resident.Frames.SwapIO(held => held.AddOrUpdate(picture.Frame, frame))
            from updated in progress
            select unit)
           select unit;

    [SupportedOSPlatform("macos")]
    private static IO<HashMap<FrameKey, Option<CameraFrame>>> OptionalFrames(Option<Resident> prior, Seq<FrameKey> keys)
        => prior.Match(Some: _ => keys.Distinct().MapM(key => Retained(prior, key).Map(frame => frame.Map(_ => (key, frame))))
                .Map(static frames => toHashMap(frames.Somes())),
            None: static () => IO.pure(HashMap<FrameKey, Option<CameraFrame>>()));

    [SupportedOSPlatform("macos")]
    private static IO<Option<CameraFrame>> Retained(Option<Resident> prior, FrameKey key)
        => Scopes.Acquired(IO.lift(() => prior.Bind(held => held.Frames.Value.Find(key).Bind(identity))
            .Bind(held => held.Texture.Retain().Map(texture => held with { Texture = texture }))));

    [SupportedOSPlatform("macos")]
    private Fin<Unit> Presented(RhinoViewport viewport, MTLViewport region, RectangleF area,
        Pass pass, CameraFrame frame, Option<IMTLTexture> depth) {
        IMTLTexture source = frame.Texture.Texture;
        Option<(ColorEncoding Source, ColorEncoding Destination)> color = frame.ColorSpace.Filter(static space => space.IsSrgb)
            .Map(static _ => (ColorEncoding.Srgb, ColorEncoding.Srgb));
        Option<HalfPlane> cut = Side.Map(static edge => new HalfPlane(edge, LineSide.Left));
        return Projection switch {
            PictureProjection.Matched or PictureProjection.Screen => Flat(),
            PictureProjection.Standing => Projected(None),
            PictureProjection.Worn worn => Projected(Some(worn)),
        };

        Fin<Unit> Flat() {
            pass.Encoder.SetViewport(new MTLViewport(area.X, area.Y, area.Width, area.Height, 0d, 1d));
            try {
                return pass.Presenter.Draw(pass.Encoder, pass.Target, source, Opacity, halfPlane: cut, clip: Clip, color: color);
            } finally {
                pass.Encoder.SetViewport(region);
            }
        }

        Fin<Unit> Projected(Option<PictureProjection.Worn> worn)
            => from camera in Camera.Imaging
               let scale = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
               let worldToClip = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Clip) * Transform.Scale(Point3d.Origin, 1d / scale)
               let metal = Transform.Identity with { M22 = -0.5d, M23 = 0.5d }
               let grid = worn.Map(static held => (Columns: held.GridWidth, Rows: held.GridHeight, Jump: held.JumpThreshold, Fallback: held.FallbackOpacity))
                   .IfNone((1, 1, 0f, 1f))
               from drawn in pass.Presenter.DrawProjected(pass.Encoder, pass.Target, source, depth,
                   new ProjectedFrame(MemoryMarshal.Cast<float, Matrix4x4>((metal * worldToClip).ToFloatArray(rowDominant: false))[0],
                       camera, (float)(Camera.TargetDepth * scale), grid.Columns, grid.Rows, grid.Jump),
                   Opacity * (depth.IsNone ? grid.Fallback : 1f), halfPlane: cut, clip: Clip, color: color)
               select drawn;
    }
}
