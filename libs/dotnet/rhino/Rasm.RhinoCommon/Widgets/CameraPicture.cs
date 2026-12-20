using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Color;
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
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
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

    public Option<CameraFrame> Retain() => Texture.Retain().Map(texture => this with { Texture = texture });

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
    public Option<(TimeProvider Clock, Rasm.Presentation.Styling.TimingCurve Curve)> Transition { get; init; }
    public Schedule Retry { get; init; } = Schedule.Never;
    public float Opacity { get; init; } = 1f;

    internal readonly record struct Track(PictureProjection Projection, Option<object> Group, object Identity);

    internal readonly record struct FrameKey(Track Track, CameraView Camera, object Content);

    internal FrameKey Frame => new(new Track(Projection, FrameGroup, Identity), Camera, Content);

    internal bool AwaitingAdoption { get; init; }

    internal CameraPicture In(Option<Guid> viewport)
        => viewport.IsSome && Projection is PictureProjection.Matched { Viewport.IsNone: true }
            ? this with { Projection = new PictureProjection.Matched(viewport) } : this;

    internal bool SamePlacement(CameraPicture other)
        => Frame == other.Frame && Opacity == other.Opacity && Clip == other.Clip && Side == other.Side
            && Transition == other.Transition && AwaitingAdoption == other.AwaitingAdoption && Unavailable == other.Unavailable;

    internal CameraPicture Adopted(HashMap<FrameKey, bool> readiness)
        => Unavailable.IsSome && Status(readiness).IsNone ? this with { AwaitingAdoption = true } : this;

    private Option<bool> Status(HashMap<FrameKey, bool> readiness) {
        FrameKey frame = Frame;
        return readiness.Find(frame) || Conversions.Present(FrameGroup.IsNone && readiness.Exists((key, ready) => ready && key.Track == frame.Track), value: true);
    }

    internal static Seq<WidgetPart> WithPlaceholders(WidgetPart part, HashMap<FrameKey, bool> readiness) {
        Seq<(CameraPicture Picture, string Label)> waiting = part.Primitives.Choose(static primitive => Optional(primitive as CameraPicture))
            .Map(picture => picture.In(part.Viewport))
            .Choose(picture => from words in picture.Unavailable
                               let status = picture.Status(readiness)
                               where status != Some(value: true)
                               select (Picture: picture, Label: status.IsNone ? words.Loading : words.Failed)).Strict();
        return waiting.IsEmpty
            ? [part]
            : (Seq(part with { Primitives = part.Primitives.Filter(Visible) }) + waiting.Choose(row => row.Picture.Placeholder(row.Label, part.Viewport)))
                .Filter(static held => !held.Primitives.IsEmpty)
                .Strict();

        bool Visible(Primitive primitive) => primitive is not CameraPicture picture || !waiting.Exists(row => row.Picture.Frame == picture.In(part.Viewport).Frame);
    }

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

    internal Seq<Point3d> Outline
        => (Projection, Clip.IfNone(s_whole)) switch {
            (PictureProjection.Screen, _) => [],
            (PictureProjection.Matched or PictureProjection.Standing or PictureProjection.Worn, var crop)
                when Opacity > 0f && crop.Low.X < crop.High.X && crop.Low.Y < crop.High.Y => Cut(Camera.Sheet, crop, Side),
            (PictureProjection.Matched or PictureProjection.Standing or PictureProjection.Worn, _) => [],
        };

    private static Seq<Point3d> Corners(Rectangle3d sheet) => [sheet.Corner(3), sheet.Corner(2), sheet.Corner(1), sheet.Corner(0)];

    private static Seq<Point3d> Cut(Rectangle3d sheet, UnitRect crop, Option<UnitLine> side) {
        Vector2 low = crop.Low.Vector;
        Vector2 high = crop.High.Vector;
        Seq<Vector2> corners = [low, new(high.X, low.Y), high, new(low.X, high.Y)];
        return side.Map(edge => Clipped(corners, edge)).IfNone(corners).Map(uv => sheet.PointAt(uv.X, 1d - uv.Y)).Distinct().Strict();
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

    [SupportedOSPlatform("macos")]
    private readonly record struct Placement(MTLViewport Region, RectangleF Area, SKRect Located, SKRect Surface, Size Size);

    [SupportedOSPlatform("macos")]
    private Option<Placement> Framed(RhinoViewport viewport, Size client, System.Drawing.Point origin, Size pixels, bool batched) {
        Rectangle local = viewport.Bounds;
        SKRect drawable = SKRect.Create(local.Width, local.Height);
        SKRect sheet = Projection is PictureProjection.Screen
            ? drawable.AspectFit(new SKSize(Camera.Pixels.Width, Camera.Pixels.Height))
            : Bounds(viewport, Corners(Camera.Sheet));
        SKRect bounds = Projection is PictureProjection.Screen || batched || (Clip.IsNone && Side.IsNone) ? sheet : Bounds(viewport, Outline);
        Vector2 scale = new((float)pixels.Width / client.Width, (float)pixels.Height / client.Height);
        float Edge(float edge) => batched ? edge : float.Round(edge, MidpointRounding.ToEven);
        RectangleF area = RectangleF.FromLTRB(
            Edge((origin.X + sheet.Left) * scale.X), Edge((origin.Y + sheet.Top) * scale.Y),
            Edge((origin.X + sheet.Right) * scale.X), Edge((origin.Y + sheet.Bottom) * scale.Y));
        return bounds is { Width: > 0f, Height: > 0f } && client is { Width: > 0, Height: > 0 }
            && area is { Width: > 0f, Height: > 0f } && drawable.IntersectsWith(bounds)
            ? Some(new Placement(
                new MTLViewport(origin.X * scale.X, origin.Y * scale.Y, local.Width * scale.X, local.Height * scale.Y, 0d, 1d),
                area,
                SKRect.Create(bounds.Left + origin.X, bounds.Top + origin.Y, bounds.Width, bounds.Height),
                SKRect.Create(area.X / pixels.Width, area.Y / pixels.Height, area.Width / pixels.Width, area.Height / pixels.Height),
                Projection is PictureProjection.Matched or PictureProjection.Screen ? DrawableSize(area, pixels) : Camera.Pixels))
            : None;
    }

    private Option<UnitRect> Snapped(Vector2 grid)
        => Clip.Map(crop => new UnitRect(
            UnitPoint.Clamped(Vector2.Round(crop.Low.Vector * grid) / grid),
            UnitPoint.Clamped(Vector2.Round(crop.High.Vector * grid) / grid)));

    // --- [SHOWING]

    private readonly record struct Slot(bool Grouped, object Id, PictureProjection Projection);

    private Slot Batch => new(FrameGroup.IsSome, FrameGroup.IfNone(Identity), Projection);

    private sealed record Request(Seq<FrameKey> Content, Size Size, nint Device, Option<IO<Option<TextureLease>>> Depth) {
        internal bool Coordinated => Content.Head.Exists(static key => key.Track.Group.IsSome);
    }

    private readonly record struct SlotKey(uint View, Guid Viewport, nint Device, Slot Slot, int Ordinal);

    [SupportedOSPlatform("macos")]
    private sealed record Frames(HashMap<FrameKey, CameraFrame> Standing, HashMap<FrameKey, Fin<CameraFrame>> Loaded) : IDisposable {
        internal static Frames Empty { get; } = new([], []);

        internal Option<CameraFrame> Exact(FrameKey key) => Loaded.Find(key).Bind(static loaded => loaded.ToOption());

        internal Option<CameraFrame> Shown(FrameKey key) => Standing.Find(key) | Exact(key);

        internal Option<bool> Ready(FrameKey key) => Loaded.Find(key).Map(static loaded => loaded.IsSucc);

        internal Frames Stored(FrameKey key, Fin<CameraFrame> frame) => this with { Loaded = Loaded.AddOrUpdate(key, frame) };

        internal Frames Refused(FrameKey key, Error error)
            => Standing.ContainsKey(key) ? this with { Standing = Standing.Remove(key) } : Stored(key, error);

        internal Frames Settled => this with { Standing = [] };

        internal Seq<CameraFrame> Leaving(Frames next) {
            Seq<CameraFrame> kept = next.Leases;
            return Leases.Filter(frame => !kept.Exists(held => ReferenceEquals(held, frame))).Strict();
        }

        private Seq<CameraFrame> Leases => (toSeq(Standing.Values) + toSeq(Loaded.Values).Choose(static loaded => loaded.ToOption())).Strict();

        internal static HashMap<FrameKey, CameraFrame> Retained(Seq<(FrameKey Key, CameraFrame Frame)> rows)
            => toHashMap(rows.Choose(static row => row.Frame.Retain().Map(frame => (row.Key, frame))));

        public void Dispose() => Leases.Iter(static frame => frame.Dispose());
    }

    [SupportedOSPlatform("macos")]
    private sealed record Resident(Request Request, Resources Resources, Option<TextureLease> Depth) {
        internal Ref<Frames> Held { get; } = Ref(Frames.Empty);

        internal IO<Unit> Changed(Func<Frames, Frames> next)
            => atomicIO(() => (Prior: Held.Value, Next: Held.Swap(next)))
                .Bind(static change => IO.lift(() => change.Prior.Leaving(change.Next).Iter(static frame => frame.Dispose())));

        internal Frames Offered(Request next, bool standIns) {
            Frames held = Held.Value;
            HashMap<FrameKey, CameraFrame> exact = Request.Size == next.Size
                ? Frames.Retained(next.Content.Choose(key => held.Exact(key).Map(frame => (key, frame))).Strict())
                : [];
            Seq<(FrameKey Key, CameraFrame Frame)> standing = (standIns, next.Coordinated) switch {
                (false, _) => [],
                (true, true) when exact.Count == next.Content.Count => [],
                (true, true) => next.Content.Choose(key => held.Shown(key).Map(frame => (key, frame))).Strict() is var compatible
                    && compatible.Count == next.Content.Count ? compatible : [],
                (true, false) => next.Content.Filter(key => !exact.ContainsKey(key)).Choose(key => Displayed(held, key).Map(frame => (key, frame))).Strict(),
            };
            return new(Frames.Retained(standing),
                exact.Map(static Fin<CameraFrame> (CameraFrame frame) => frame));
        }

        private Option<CameraFrame> Displayed(Frames held, FrameKey key)
            => held.Shown(key) is { IsSome: true } shown ? shown : Request.Content.Filter(prior => prior.Track == key.Track).Choose(held.Shown).Head;
    }

    [SupportedOSPlatform("macos")]
    private sealed record Page(Owned<Resident> Resident, Owned<Request> Attempt);

    internal static IO<Atom<HashMap<uint, CameraSample>>> Shown(Atom<Seq<CameraPicture>> pictures, Atom<HashMap<FrameKey, bool>> ready, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? from scope in IO.env
              from tolerances in Tolerances.Read(document)
              from samples in Scopes.Acquired(atomIO(HashMap<uint, CameraSample>()), static held => held.SwapIO(static _ => []).Map(unit))
              from progressed in MainLoop.Mailbox<SlotKey, IO<Unit>>(static rows => Calls.Each(toSeq(rows.Values)).Map(unit).OnMainThread)
              from enabled in new Display(pictures, ready, document, samples, tolerances, scope, progressed).Enabled
              select samples
            : pictures.ValueIO.Bind(static held => held.IsEmpty
                ? atomIO(HashMap<uint, CameraSample>())
                : IO.fail<Atom<HashMap<uint, CameraSample>>>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));

    [SupportedOSPlatform("macos")]
    private sealed class Display(
        Atom<Seq<CameraPicture>> pictures,
        Atom<HashMap<FrameKey, bool>> ready,
        RhinoDoc document,
        Atom<HashMap<uint, CameraSample>> samples,
        Tolerances tolerances,
        EnvIO scope,
        Func<SlotKey, IO<Unit>, IO<Unit>> progressed) {
        private readonly Ref<HashMap<SlotKey, Page>> _pages = Ref(HashMap<SlotKey, Page>());
        private readonly Atom<HashMap<nint, ViewportPresenter>> _presenters = Atom(HashMap<nint, ViewportPresenter>());
        private readonly Atom<HashMap<(uint View, Track Track), Rasm.Presentation.Mounting.Morph<UnitRect>>> _clips = Atom(HashMap<(uint, Track), Rasm.Presentation.Mounting.Morph<UnitRect>>());
        private readonly Atom<HashMap<(uint View, FrameStage Stage), CameraSample>> _sampled = Atom(HashMap<(uint, FrameStage), CameraSample>());

        internal IO<Unit> Enabled
            => new ViewConduit(
                new ConduitChannel.Drawn(FrameStage.Overlay, args => Draw(args, FrameStage.Overlay)),
                new ConduitChannel.Drawn(FrameStage.AfterObjects, args => Draw(args, FrameStage.AfterObjects)),
                new ConduitChannel.Drawn(FrameStage.Foreground, args => Draw(args, FrameStage.Foreground))).Enable(new Redraw.Overlays())
                >> HostEvent.Of(pictures).Within(_ => pictures.ValueIO.Bind(Trimmed).OnMainThread)
                >> HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
                    .Within(args => Trim(key => key.View == args.View.RuntimeSerialNumber, pictures.Value).OnMainThread);

        private IO<Unit> Trimmed(Seq<CameraPicture> current) => Trim(key => !current.Exists(picture => picture.Batch == key.Slot), current);

        private IO<Unit> Trim(Func<SlotKey, bool> removed, Seq<CameraPicture> current)
            => from prior in _pages.Exchange(held => held.Filter((key, _) => !removed(key)))
               from retired in Retire(toSeq(prior.Filter((key, _) => removed(key)).Values))
               let alive = toHashSet(toSeq(_pages.Value.Keys).Map(static key => key.View))
               let tracks = toHashSet(current.Map(static picture => picture.Frame.Track))
               let keys = toHashSet(current.Map(static picture => picture.Frame))
               from eased in _clips.SwapIO(held => held.Filter((key, _) => alive.Contains(key.View) && tracks.Contains(key.Track)))
               from forgotten in ready.SwapIO(held => held.Filter((key, _) => tracks.Contains(key.Track)))
               from pruned in _sampled.SwapIO(held => held.Filter((key, sample) => alive.Contains(key.View) && keys.Contains(sample.Source)))
               from trimmed in samples.SwapIO(held => held.Filter((key, sample) => alive.Contains(key) && keys.Contains(sample.Source)))
               select unit;

        private void Draw(DrawEventArgs args, FrameStage stage)
            => _ = (args.Viewport.ParentView, FrameStage.Completes(args.Display)) switch {
                (null, false) => unit,
                (_, true) when stage == FrameStage.Overlay => unit,
                (_, false) when stage == FrameStage.Foreground => unit,
                (var view, _) when (args.RhinoDoc ?? view?.Document)?.RuntimeSerialNumber == document.RuntimeSerialNumber =>
                    ignore(Session.Run((args.Display.Technology is DisplayTechnology.Metal ? Visible(args.Viewport, view, stage) : []) switch {
                        [] => Sampled(args, view, stage, None),
                        var active => MetalFrame.Read(args.Display, tolerances.Absolute).Bind(frame => Paint(args, frame, view, active, stage)).Bracket(),
                    })),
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
                   select Presenter(handle).Bind(presenter => Passed(args, view, active, stage, new Pass(frame, encoder, queue, presenter, handle))))
                    .IfFail(_ => Sampled(args, view, stage, None));

        private IO<ViewportPresenter> Presenter(nint handle)
            => _presenters.Value.Find(handle).Match(Some: IO.pure, None: () => Presenting(handle));

        private IO<ViewportPresenter> Presenting(nint handle)
            => Scopes.Owned(Scopes.Acquired(Calls.Of(() => Runtime.GetINativeObject<IMTLDevice>(handle, owns: false)))
                    .Bind(static retained => use(() => new ViewportPresenter(retained))))
                .Scoped(Some(scope))
                .Bind(held => _presenters.SwapIO(cache => cache.TryAdd(handle, held.Value))
                    .Bind(cache => ReferenceEquals(cache[handle], held.Value) ? IO.pure(held.Value) : held.Release.Map(_ => cache[handle])));

        private IO<Unit> Passed(DrawEventArgs args, RhinoView? view, Seq<CameraPicture> active, FrameStage stage, Pass pass) {
            Seq<Seq<CameraPicture>> batches = toSeq(active.GroupAdjacent(static picture => (picture.Batch, picture.Camera))).Map(static batch => toSeq(batch).Strict()).Strict();
            return batches.Map((batch, index) => (Batch: batch, Ordinal: batches.Take(index).Filter(prior => prior[0].Batch == batch[0].Batch).Count))
                .MapM(row => Placed(args, view, row.Batch, row.Ordinal, pass, single: active.Count is 1))
                .Bind(shown => Sampled(args, view, stage, shown.Somes().Last));
        }

        private IO<Unit> Sampled(DrawEventArgs args, RhinoView? view, FrameStage stage, Option<CameraSample> sample)
            => view is not null && view.ActiveViewportID == args.Viewport.Id && !FrameStage.Completes(args.Display)
                ? Publish(view.RuntimeSerialNumber, stage, sample)
                : unitIO;

        private IO<Unit> Publish(uint serial, FrameStage stage, Option<CameraSample> sample)
            => from current in _sampled.SwapIO(held => sample.Match(
                   Some: value => held.AddOrUpdate((serial, stage), value),
                   None: () => held.Remove((serial, stage))))
               let top = current.Find((serial, FrameStage.Overlay)) | current.Find((serial, FrameStage.AfterObjects))
               from published in samples.SwapMaybeIO(held => Conversions.Present(held.Find(serial) != top, top.Match(
                   Some: value => held.AddOrUpdate(serial, value),
                   None: () => held.Remove(serial))))
               select unit;

        private IO<Option<CameraSample>> Placed(DrawEventArgs args, RhinoView? view, Seq<CameraPicture> batch, int ordinal, Pass pass, bool single)
            => from live in IO.lift(() => Optional(view).Filter(_ => !FrameStage.Completes(args.Display)))
               from drawn in live.Match(Some: held => batch.MapM(picture => Eased(held, picture)), None: () => IO.pure(batch))
               from pixels in IO.lift(() => args.Display.FrameSize)
               let local = args.Viewport.Bounds
               let client = live.Map(static held => held.MainViewport.Bounds.Size).IfNone(local.Size)
               let origin = live.Exists(held => held.MainViewport.Id != args.Viewport.Id) ? local.Location : System.Drawing.Point.Empty
               from sample in drawn[0].Framed(args.Viewport, client, origin, pixels, drawn[0].FrameGroup.IsSome).Match(
                   Some: placement => Residing(args, view, live, drawn, ordinal, pass, placement)
                       .Bind(resident => Painted(args, live.IsSome, drawn, pass, placement, single, resident)),
                   None: static () => IO.pure(Option<CameraSample>.None))
               select sample;

        private IO<CameraPicture> Eased(RhinoView view, CameraPicture picture)
            => picture.Transition.Match(Some: transition => Morphed(view, picture, transition), None: () => IO.pure(picture));

        private IO<CameraPicture> Morphed(RhinoView view, CameraPicture picture, (TimeProvider Clock, Rasm.Presentation.Styling.TimingCurve Curve) transition)
            => from now in IO.lift(() => NodaTime.Duration.FromTimeSpan(transition.Clock.GetElapsedTime(0L)))
               let key = (view.RuntimeSerialNumber, picture.Frame.Track)
               let target = picture.Clip.IfNone(s_whole)
               from morph in _clips.SwapIO(held => held.AddOrUpdate(key, held.Find(key)
                   .Map(prior => prior.Retargeted(target, now, transition.Curve))
                   .IfNone(() => new Rasm.Presentation.Mounting.Morph<UnitRect>(target, target, now, transition.Curve)))).Map(held => held[key])
               from requested in unless(morph.Settled(now), MainLoop.Post(RedrawFor(view, picture.Projection))).As()
               select picture with { Clip = Some(morph.At(now)) };

        private IO<Resident> Residing(DrawEventArgs args, RhinoView? view, Option<RhinoView> live, Seq<CameraPicture> drawn, int ordinal, Pass pass, Placement placement) {
            Request request = new(drawn.Map(static picture => picture.Frame).Distinct().Strict(), placement.Size, pass.Device,
                drawn[0].Projection is PictureProjection.Worn worn ? Some(worn.Depth) : None);
            Option<SlotKey> key = Optional(view).Map(held => new SlotKey(held.RuntimeSerialNumber, args.Viewport.Id, pass.Device, drawn[0].Batch, ordinal));
            return (from shown in live from slot in key select (View: shown, Slot: slot)).Match(
                Some: target => Resolved(target.Slot, drawn, request, target.View),
                None: () => Captured(key, drawn, request));
        }

        private IO<Resident> Resolved(SlotKey key, Seq<CameraPicture> drawn, Request request, RhinoView view)
            => IO.lift(() => _pages.Value.Find(key).Map(static page => page.Resident.Value).Filter(resident => resident.Request == request))
                .Bind(found => found.Match(Some: IO.pure, None: () => Begin(key, drawn, request, view)));

        private IO<Resident> Begin(SlotKey key, Seq<CameraPicture> drawn, Request request, RhinoView view)
            => (from resident in Scopes.Owned(Opened(request))
                from attempt in Scopes.Owned(IO.pure(request))
                let page = new Page(resident, attempt)
                from prior in _pages.Exchange(held => held.AddOrUpdate(key, page))
                from carried in Carry(resident.Value, prior.Find(key).Map(static held => held.Resident.Value), standIns: true)
                from retired in Retire(prior.Find(key).ToSeq())
                from status in Status(drawn, resident.Value)
                from loading in Scopes.Forked(Loading(key, drawn, page, RedrawFor(view, drawn[0].Projection))
                    | @catch(static error => !error.IsCancellation,
                        static error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))))).Scoped(Some(attempt.Scope))
                select resident.Value).Scoped(Some(scope));

        private IO<Resident> Captured(Option<SlotKey> key, Seq<CameraPicture> drawn, Request request)
            => from resident in Opened(request)
               from carried in Carry(resident, key.Bind(_pages.Value.Find).Map(static page => page.Resident.Value), standIns: false)
               from loaded in Pending(drawn, resident).MapM(picture => Load(picture, resident, unitIO))
               select resident;

        private IO<Unit> Loading(SlotKey key, Seq<CameraPicture> batch, Page page, IO<Unit> redraw)
            => Pending(batch, page.Resident.Value)
                .MapM(picture => Scopes.Forked(Load(picture, page.Resident.Value,
                    page.Resident.Value.Request.Coordinated ? unitIO : Progress(key, batch, page, picture.Frame, redraw))))
                .Bind(static forks => forks.MapM(static fork => fork.Await))
                .Bind(_ => MainLoop.Post(Current(key, page, page.Resident.Value.Changed(static held => held.Settled) >> Status(batch, page.Resident.Value) >> redraw)));

        private IO<Unit> Progress(SlotKey key, Seq<CameraPicture> batch, Page page, FrameKey frame, IO<Unit> redraw)
            => IO.lift(() => page.Resident.Value.Held.Value.Standing.ContainsKey(frame))
                .Bind(standing => standing ? unitIO : progressed(key, Current(key, page, Status(batch, page.Resident.Value) >> redraw)));

        private IO<Unit> Current(SlotKey key, Page page, IO<Unit> work)
            => IO.lift(() => _pages.Value.Find(key).Exists(held => ReferenceEquals(held, page))).Bind(current => when(current, work).As());

        private IO<Option<CameraSample>> Painted(DrawEventArgs args, bool live, Seq<CameraPicture> drawn, Pass pass, Placement placement, bool single, Resident resident)
            => from frames in IO.lift(() => resident.Held.Value)
               let coordinated = resident.Request.Coordinated
               let complete = frames.Loaded.Count == resident.Request.Content.Count
               let adopted = !live || !coordinated || drawn.ForAll(static picture => !picture.AwaitingAdoption)
               from painted in drawn.Filter(picture => adopted && (!live || !picture.AwaitingAdoption))
                   .Choose(picture => (coordinated && !complete ? frames.Standing.Find(picture.Frame) : frames.Shown(picture.Frame))
                       .Map(frame => (Picture: picture, Frame: frame)))
                   .MapM(row => Painting(args, pass, placement, resident, row.Picture, row.Frame))
               from refused in when(live && painted.Exists(static row => row.IsNone), Status(drawn, resident)).As()
               select Sample(args, drawn, placement, single, painted.Somes().Head);

        private static IO<Option<CameraFrame>> Painting(DrawEventArgs args, Pass pass, Placement placement, Resident resident, CameraPicture picture, CameraFrame frame)
            => from result in IO.lift(() => picture.Presented(args.Viewport, pass, placement, frame, resident.Depth)).Try().runFin.As()
               from settled in result.Match(
                   Succ: static _ => unitIO,
                   Fail: error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))) >> resident.Changed(held => held.Refused(picture.Frame, error)))
               select result.ToOption().Map(_ => frame);

        private static Option<CameraSample> Sample(DrawEventArgs args, Seq<CameraPicture> drawn, Placement placement, bool single, Option<CameraFrame> shown)
            => from frame in shown
               where single && drawn.Count is 1 && drawn[0] is { Projection: PictureProjection.Matched, Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true }
               let sample = new CameraSample(args.Viewport.Id, drawn[0].Frame, frame.Tones.Map(field => field with { Bounds = placement.Located })) {
                   Surface = frame.ColorSpace.Map(colors => (frame.Texture, colors, placement.Surface)),
               }
               where sample.Tones.IsSome || sample.Surface.IsSome
               select sample;

        private IO<Unit> Status(Seq<CameraPicture> batch, Resident resident)
            => ready.SwapMaybeIO(prior => resident.Held.Value is var frames
                && (!resident.Request.Coordinated || frames.Loaded.Count == resident.Request.Content.Count)
                    ? Readiness(prior, batch, frames) : None).Map(unit);

        private static Option<HashMap<FrameKey, bool>> Readiness(HashMap<FrameKey, bool> prior, Seq<CameraPicture> batch, Frames frames) {
            Seq<FrameKey> current = batch.Map(static picture => picture.Frame).Strict();
            HashMap<FrameKey, bool> next = batch.Filter(static picture => picture.Unavailable.IsSome)
                .Choose(picture => frames.Ready(picture.Frame).Map(found => (Key: picture.Frame, Ready: found)))
                .Fold(prior, (held, frame) => held
                    .Filter((key, _) => key.Track != frame.Key.Track || current.Exists(wanted => wanted == key))
                    .AddOrUpdate(frame.Key, frame.Ready));
            return Conversions.Present(next != prior, next);
        }

        private static IO<Unit> RedrawFor(RhinoView view, PictureProjection projection)
            => projection is PictureProjection.Matched or PictureProjection.Screen ? IO.lift(view.RedrawOverlays) : IO.lift(view.Redraw);

        private static IO<Unit> Retire(Seq<Page> pages)
            => IO.lift(() => pages.Iter(static page => ignore(Session.StartAsync(page.Attempt.Release.Ensuring(page.Resident.Release), nameof(CameraPicture)))));
    }

    [SupportedOSPlatform("macos")]
    private sealed record Pass(MetalFrame Frame, IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter, nint Device) {
        internal PresentTarget Target => new(Frame.ColorFormats.First, Frame.ColorFormats.Second, Frame.DepthFormat, Frame.StencilFormat, Frame.SampleCount, Blend: true);
    }

    [SupportedOSPlatform("macos")]
    private static IO<Resident> Opened(Request request)
        => (from resources in Scopes.Acquired(Resources.NewIO(parent: null), static held => held.DisposeIO())
            from depth in request.Depth.Match(
                Some: read => Scopes.Acquired(read
                    | @catch(static error => !error.IsCancellation, static _ => IO.pure(Option<TextureLease>.None))).Scoped(resources),
                None: static () => IO.pure(Option<TextureLease>.None))
            select new Resident(request, resources, depth))
            .Bind(static resident => Scopes.Acquired(IO.pure(resident), static held => IO.lift(() => held.Held.Value.Dispose())));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Carry(Resident resident, Option<Resident> prior, bool standIns)
        => IO.lift(() => prior.Map(held => held.Offered(resident.Request, standIns)).IfNone(Frames.Empty))
            .Bind(offered => resident.Changed(_ => offered))
            .Uninterrupted;

    [SupportedOSPlatform("macos")]
    private static Seq<CameraPicture> Pending(Seq<CameraPicture> batch, Resident resident)
        => toSeq(batch.DistinctBy(static picture => picture.Frame)).Filter(picture => !resident.Held.Value.Loaded.ContainsKey(picture.Frame)).Strict();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Load(CameraPicture picture, Resident resident, IO<Unit> progress)
        => (Rendered(picture, resident.Request).Scoped(resident.Resources)
                .RetryWhile(picture.Retry, static error => !error.IsCancellation)
                .Bind(frame => resident.Changed(held => held.Stored(picture.Frame, frame)))
            | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error, nameof(CameraPicture)))
                >> resident.Changed(held => held.Stored(picture.Frame, error))))
           >> progress;

    [SupportedOSPlatform("macos")]
    private static IO<CameraFrame> Rendered(CameraPicture picture, Request request)
        => (from frame in Scopes.Acquired(IO.lift(() => picture.Render(request.Size)).Bind(identity))
            from drawable in IO.lift(Drawable(frame.Texture, request.Device))
            select frame).BracketFail();

    [SupportedOSPlatform("macos")]
    private static Fin<Unit> Drawable(TextureLease lease, nint device) {
        IMTLTexture texture = lease.Texture;
        return Fault.Unless(texture.Device.Handle == device && texture.TextureType is MTLTextureType.k2D && !texture.FramebufferOnly
            && texture.StorageMode is not MTLStorageMode.Memoryless && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(MTLTextureUsage.ShaderRead)),
            RhinoReason.Unsupported, lease.Shape);
    }

    [SupportedOSPlatform("macos")]
    private Fin<Unit> Presented(RhinoViewport viewport, Pass pass, Placement placement, CameraFrame frame, Option<TextureLease> depth) {
        IMTLTexture source = frame.Texture.Reading(pass.Queue);
        Option<IMTLTexture> under = depth.Map(held => held.Reading(pass.Queue));
        Option<(ColorEncoding Source, ColorEncoding Destination)> color = frame.ColorSpace.Filter(static space => space.IsSrgb)
            .Map(static _ => (ColorEncoding.Srgb, ColorEncoding.Srgb));
        Option<HalfPlane> cut = Side.Map(static edge => new HalfPlane(edge, LineSide.Left));
        return Projection switch {
            PictureProjection.Matched or PictureProjection.Screen => Flat(),
            PictureProjection.Standing => Projected(None),
            PictureProjection.Worn worn => Projected(Some(worn)),
        };

        Fin<Unit> Flat() {
            pass.Encoder.SetViewport(new MTLViewport(placement.Area.X, placement.Area.Y, placement.Area.Width, placement.Area.Height, 0d, 1d));
            try {
                return pass.Presenter.Draw(pass.Encoder, pass.Target, source, Opacity, halfPlane: cut,
                    clip: FrameGroup.IsSome ? Clip : Snapped(new Vector2(placement.Area.Width, placement.Area.Height)), color: color);
            } finally {
                pass.Encoder.SetViewport(placement.Region);
            }
        }

        Fin<Unit> Projected(Option<PictureProjection.Worn> worn)
            => from camera in Camera.Imaging
               let scale = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
               let worldToClip = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Clip) * Transform.Scale(Point3d.Origin, 1d / scale)
               let metal = Transform.Identity with { M22 = -0.5d, M23 = 0.5d }
               let grid = worn.Map(static held => (Columns: held.GridWidth, Rows: held.GridHeight, Jump: held.JumpThreshold, Fallback: held.FallbackOpacity))
                   .IfNone((1, 1, 0f, 1f))
               from drawn in pass.Presenter.DrawProjected(pass.Encoder, pass.Target, source, under,
                   new ProjectedFrame(MemoryMarshal.Cast<float, Matrix4x4>((metal * worldToClip).ToFloatArray(rowDominant: false))[0],
                       camera, (float)(Camera.TargetDepth * scale), grid.Columns, grid.Rows, grid.Jump),
                   Opacity * (under.IsNone ? grid.Fallback : 1f), halfPlane: cut,
                   clip: Snapped(new Vector2(Camera.Pixels.Width, Camera.Pixels.Height)), color: color)
               select drawn;
    }
}
