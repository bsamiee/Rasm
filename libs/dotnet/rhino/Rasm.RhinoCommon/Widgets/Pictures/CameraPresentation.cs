using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Mounting;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets.Pictures;

[SupportedOSPlatform("macos")]
internal sealed class CameraPresentation(
    Atom<Seq<CameraPicture>> pictures,
    Atom<HashMap<CameraPicture.FrameKey, bool>> ready,
    RhinoDoc document,
    Atom<HashMap<uint, CameraSample>> samples,
    Tolerances tolerances,
    EnvIO scope,
    Func<CameraPresentation.SlotKey, IO<Unit>, IO<Unit>> progressed) {
    private static readonly ColorMetadata s_srgb = ColorMetadata.FromContent(new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Srgb));

    internal readonly record struct SlotKey(uint View, Guid Viewport, NativeHandle Device, CameraPicture.Slot Slot, int Ordinal);

    private sealed record Request(Seq<CameraPicture.FrameKey> Content, Size Size, NativeHandle Device) {
        internal bool Coordinated => Content[0].Track.Group.IsSome;
        internal Option<IO<Option<TextureLease>>> Depth => Content[0].Track.Projection is PictureProjection.Worn worn ? Some(worn.Depth) : None;
    }

    private sealed record Frame(Option<CameraFrame> Fallback, Option<Fin<CameraFrame>> Result) {
        internal static Frame Pending { get; } = new(None, None);
        internal Option<CameraFrame> Exact => Result.Bind(static found => found.ToOption());
        internal Option<CameraFrame> Shown(bool complete = true) => Fallback || Exact.Filter(_ => complete);
        internal Seq<CameraFrame> Leases => Fallback.ToSeq() + Exact.ToSeq();
    }

    private sealed record Resident(Request Request, Resources Resources, Option<TextureLease> Depth) {
        internal Ref<HashMap<CameraPicture.FrameKey, Frame>> Frames { get; } = Ref(toHashMap(Request.Content.Map(static key => (key, Frame.Pending))));

        private static IEnumerable<CameraFrame> Leases(HashMap<CameraPicture.FrameKey, Frame> frames) => frames.Values.SelectMany(static held => held.Leases);

        internal IO<Unit> Changed(Func<HashMap<CameraPicture.FrameKey, Frame>, HashMap<CameraPicture.FrameKey, Frame>> next)
            => atomicIO(() => (Prior: Frames.Value, Next: Frames.Swap(next))).Bind(change =>
                IO.lift(() => toSeq(Leases(change.Prior).Except<CameraFrame>(Leases(change.Next), ReferenceEqualityComparer.Instance)).Iter(static frame => frame.Dispose())));

        internal void DisposeFrames() => toSeq(Leases(Frames.Value)).Iter(static frame => frame.Dispose());

        internal HashMap<CameraPicture.FrameKey, Frame> Reused(Request next, bool standIns) {
            HashMap<CameraPicture.FrameKey, Frame> prior = Frames.Value;
            bool sameSize = Request.Size == next.Size;
            var candidates = next.Content.Map(key => (Key: key, Exact: prior.Find(key).Filter(_ => sameSize).Bind(static row => row.Exact),
                Fallback: standIns ? Fallback(key) : None)).Strict();
            bool completeFallback = next.Coordinated && candidates.Exists(static row => row.Exact.IsNone) && candidates.ForAll(static row => row.Fallback.IsSome);
            return toHashMap(candidates.Map(row => (row.Key, new Frame(
                row.Fallback.Filter(_ => completeFallback || (!next.Coordinated && row.Exact.IsNone)).Bind(static held => held.Retain()),
                row.Exact.Bind(static held => held.Retain()).Map<Fin<CameraFrame>>(static held => held)))));

            Option<CameraFrame> Fallback(CameraPicture.FrameKey key)
                => prior.Find(key).Bind(static row => row.Shown()) || (!next.Coordinated
                    ? Request.Content.Filter(other => other.Track == key.Track).Choose(other => prior.Find(other).Bind(static row => row.Shown())).Head : None);
        }
    }

    private sealed record Page(Owned<Resident> Resident, Owned<Unit> Loading);

    private readonly Ref<HashMap<SlotKey, Page>> _pages = Ref(HashMap<SlotKey, Page>());
    private readonly Atom<HashMap<NativeHandle, ViewportPresenter>> _presenters = Atom(HashMap<NativeHandle, ViewportPresenter>());
    private readonly Atom<HashMap<(uint View, CameraPicture.Track Track), Morph<UnitRect>>> _clips = Atom(HashMap<(uint, CameraPicture.Track), Morph<UnitRect>>());
    private readonly Atom<HashMap<(uint View, FrameStage Stage), CameraSample>> _sampled = Atom(HashMap<(uint, FrameStage), CameraSample>());

    internal IO<Unit> Enabled
        => new ViewConduit(Seq(FrameStage.Overlay, FrameStage.AfterObjects, FrameStage.Foreground)
                .Map<ConduitChannel>(stage => new ConduitChannel.Drawn(stage, args => Draw(args, stage)))).Enable(new Redraw.Overlays())
            >> HostEvent.Of(pictures).Within(_ => pictures.ValueIO.Bind(Trimmed).OnMainThread)
            >> HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
                .Within(args => Trim(key => key.View == args.View.RuntimeSerialNumber, pictures.Value).OnMainThread);

    private IO<Unit> Trimmed(Seq<CameraPicture> current) {
        HashSet<CameraPicture.Slot> slots = toHashSet(current.Map(static picture => picture.Batch));
        return Trim(key => !slots.Contains(key.Slot), current);
    }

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

    private void Draw(DrawEventArgs args, FrameStage stage) {
        RhinoView? view = args.Viewport.ParentView;
        bool complete = FrameStage.Completes(args.Display);
        if (stage == (complete ? FrameStage.Overlay : FrameStage.Foreground) || (!complete && view is null)
            || (args.RhinoDoc ?? view?.Document)?.RuntimeSerialNumber != document.RuntimeSerialNumber) return;
        IO<Unit> absent = complete ? unitIO : Sampled(args.Viewport, view, stage, None);
        LengthUnit unit = Viewports.Units(document, args.Viewport);
        _ = Session.Run((args.Display.Technology is DisplayTechnology.Metal ? Visible(args.Viewport, view, unit, stage) : []) switch {
            [] => absent,
            var active => MetalFrame.Read(args.Display, tolerances.Absolute).Bind(frame => Paint(args, frame, view, unit, active, stage, absent)).Bracket(),
        });
    }

    private Seq<CameraPicture> Visible(RhinoViewport viewport, RhinoView? view, LengthUnit unit, FrameStage stage) {
        Guid id = viewport.Id;
        uint? window = view?.RuntimeSerialNumber;
        Seq<CameraPicture> active = pictures.Value.Filter(picture => picture.Opacity > 0f && picture.Projection switch {
            PictureProjection.Matched matched => stage != FrameStage.AfterObjects && matched.Viewport.ForAll(target => target == id),
            PictureProjection.Screen screen => stage == FrameStage.Overlay && window == screen.View && view?.MainViewport.Id == id,
            PictureProjection.Standing or PictureProjection.Worn => stage == FrameStage.AfterObjects,
        }).Strict();
        Option<CameraPose> matched = active.Exists(static picture => picture.Projection is PictureProjection.Matched) ? Viewed(viewport) : None;
        return active.Filter(picture => picture.Projection is not PictureProjection.Matched || matched.Exists(current => picture.Camera.In(unit).Pose.Matches(current, tolerances)))
            .Strict();
    }

    private IO<Unit> Paint(DrawEventArgs args, MetalFrame frame, RhinoView? view, LengthUnit unit, Seq<CameraPicture> active, FrameStage stage, IO<Unit> absent)
        => stage == FrameStage.Foreground && frame.Print.IsNone && !args.Display.IsInViewCapture ? unitIO
            : (from encoder in frame.Encoder
               from device in frame.Device
               from queue in frame.Queue
               let handle = device.Handle
               select Presenter(handle).Bind(presenter => Passed(args, view, unit, active, stage, new Pass(frame, encoder, queue, presenter, handle))))
                .IfFail(_ => absent);

    private IO<ViewportPresenter> Presenter(NativeHandle handle)
        => _presenters.Value.Find(handle).Match(Some: IO.pure, None: () => Presenting(handle));

    private IO<ViewportPresenter> Presenting(NativeHandle handle)
        => Scopes.Owned(Scopes.Acquired(Calls.Of(() => Runtime.GetINativeObject<IMTLDevice>(handle, owns: false)))
                .Bind(static retained => use(() => new ViewportPresenter(retained))))
            .Scoped(Some(scope))
            .Bind(held => _presenters.SwapIO(cache => cache.TryAdd(handle, held.Value))
                .Bind(cache => ReferenceEquals(cache[handle], held.Value) ? IO.pure(held.Value) : held.Release.Map(_ => cache[handle])));

    private IO<Unit> Passed(DrawEventArgs args, RhinoView? view, LengthUnit unit, Seq<CameraPicture> active, FrameStage stage, Pass pass) {
        RhinoViewport viewport = args.Viewport;
        Option<RhinoView> live = Optional(view).Filter(_ => !FrameStage.Completes(args.Display));
        Rectangle local = viewport.Bounds;
        Size client = live.Map(static held => held.MainViewport.Bounds.Size).IfNone(local.Size);
        System.Drawing.Point origin = live.Exists(held => held.MainViewport.Id != viewport.Id) ? local.Location : System.Drawing.Point.Empty;
        Size pixels = args.Display.FrameSize;
        return toSeq(active.GroupAdjacent(static picture => (picture.Batch, picture.Camera))
                .ScanBy(static group => group.Key.Batch, static _ => (Batch: Seq<CameraPicture>(), Ordinal: -1),
                    static (prior, _, group) => (Batch: toSeq(group).Strict(), Ordinal: prior.Ordinal + 1))
                .Select(static row => row.Item2))
            .MapM(row => (live.Map(window => row.Batch.MapM(picture => Eased(window, picture))).IfNone(() => IO.pure(row.Batch)))
                .Bind(drawn => drawn[0].Framed(viewport, unit, client, origin, pixels)
                    .Traverse(placement => Placed(viewport, unit, view, live, drawn, row.Ordinal, pass, placement, active.Count is 1)).As()
                    .Map(static sample => sample.Flatten())))
            .Bind(shown => live.Map(window => Sampled(viewport, window, stage, shown.Somes().Last)).IfNone(unitIO));
    }

    private IO<Unit> Sampled(RhinoViewport viewport, RhinoView? view, FrameStage stage, Option<CameraSample> sample)
        => view is not null && view.ActiveViewportID == viewport.Id && stage != FrameStage.Foreground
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

    private IO<CameraPicture> Eased(RhinoView view, CameraPicture picture)
        => picture.Transition.Map(transition =>
            from now in IO.lift(() => NodaTime.Duration.FromTimeSpan(transition.Clock.GetElapsedTime(0L)))
            let key = (view.RuntimeSerialNumber, picture.Frame.Track)
            let target = picture.Clip.IfNone(CameraPicture.FullFrame)
            from morph in _clips.SwapIO(held => held.AddOrUpdate(key, held.Find(key)
                .Map(prior => prior.Retargeted(target, now, transition.Curve)).IfNone(() => new Morph<UnitRect>(target, target, now, transition.Curve)))).Map(held => held[key])
            from requested in unless(morph.Settled(now), MainLoop.Post(RedrawFor(view, picture.Projection))).As()
            select picture with { Clip = Some(morph.At(now)) }).IfNone(() => IO.pure(picture));

    private IO<Option<CameraSample>> Placed(RhinoViewport viewport, LengthUnit unit, RhinoView? view, Option<RhinoView> live,
        Seq<CameraPicture> drawn, int ordinal, Pass pass, CameraPicture.Placement placement, bool single) {
        CameraPicture lead = drawn[0];
        Request request = new(drawn.Map(static picture => picture.Frame).Distinct().Strict(), placement.Size, pass.Device);
        Option<SlotKey> slot = Optional(view).Map(held => new SlotKey(held.RuntimeSerialNumber, viewport.Id, pass.Device, lead.Batch, ordinal));
        Option<Resident> prior = slot.Bind(_pages.Value.Find).Map(static page => page.Resident.Value);
        IO<Resident> resident = (from window in live from key in slot select (window, key)).Match(
            Some: target => prior.Filter(held => held.Request == request).Map(IO.pure)
                .IfNone(() => Begin(target.key, drawn, request, target.window)),
            None: () => from opened in Opened(request)
                        from carried in Carry(opened, prior, standIns: false)
                        from loaded in Pending(drawn, opened).MapM(picture => Load(picture, opened, unitIO))
                        select opened);
        return resident.Bind(held => Painted(viewport, unit, live.IsSome, drawn, pass, placement, single, held));
    }

    private IO<Resident> Begin(SlotKey key, Seq<CameraPicture> drawn, Request request, RhinoView view)
        => (from resident in Scopes.Owned(Opened(request))
            from attempt in Scopes.Owned(unitIO)
            let page = new Page(resident, attempt)
            from prior in _pages.Exchange(held => held.AddOrUpdate(key, page))
            from carried in Carry(resident.Value, prior.Find(key).Map(static held => held.Resident.Value), standIns: true)
            from retired in Retire(prior.Find(key).ToSeq())
            from status in Status(drawn, resident.Value)
            from loading in Scopes.Forked(Loading(key, drawn, page, RedrawFor(view, drawn[0].Projection))
                | @catch(static error => !error.IsCancellation,
                    static error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))))).Scoped(Some(attempt.Scope))
            select resident.Value).Scoped(Some(scope));

    private IO<Unit> Loading(SlotKey key, Seq<CameraPicture> batch, Page page, IO<Unit> redraw) {
        Resident resident = page.Resident.Value;
        IO<Unit> publish = Current(key, page, Status(batch, resident) >> redraw);
        IO<Unit> Progress(CameraPicture.FrameKey frame) => IO.lift(() => resident.Frames.Value.Find(frame).Exists(static held => held.Fallback.IsSome))
            .Bind(standing => unless(standing, progressed(key, publish)).As());
        return Pending(batch, resident).MapM(picture => Scopes.Forked(Load(picture, resident, resident.Request.Coordinated ? unitIO : Progress(picture.Frame))))
            .Bind(static forks => forks.MapM(static fork => fork.Await))
            .Bind(_ => MainLoop.Post(Current(key, page, resident.Changed(static frames => frames.Map(static frame => frame with { Fallback = None }))
                >> Status(batch, resident) >> redraw)));
    }

    private IO<Unit> Current(SlotKey key, Page page, IO<Unit> work)
        => IO.lift(() => _pages.Value.Find(key).Exists(held => ReferenceEquals(held, page))).Bind(current => when(current, work).As());

    private IO<Option<CameraSample>> Painted(RhinoViewport viewport, LengthUnit unit, bool live, Seq<CameraPicture> drawn, Pass pass, CameraPicture.Placement placement, bool single, Resident resident)
        => from frames in IO.lift(() => resident.Frames.Value)
           let coordinated = resident.Request.Coordinated
           let complete = !coordinated || frames.Values.All(static held => held.Result.IsSome)
           let adopted = !live || !coordinated || drawn.ForAll(static picture => !picture.AwaitingAdoption)
           from painted in drawn.Choose(picture => frames.Find(picture.Frame).Filter(_ => adopted && (!live || !picture.AwaitingAdoption))
               .Bind(held => held.Shown(complete)).Map(frame => (Picture: picture, Frame: frame)))
               .MapM(row => Painting(viewport, unit, pass, placement, resident, row.Picture, row.Frame))
           from refused in when(live && painted.Exists(static row => row.IsNone), Status(drawn, resident)).As()
           select Sample(viewport.Id, drawn, placement, single, painted.Somes().Head);

    private static IO<Option<CameraFrame>> Painting(RhinoViewport viewport, LengthUnit unit, Pass pass, CameraPicture.Placement placement,
        Resident resident, CameraPicture picture, CameraFrame frame)
        => IO.lift<Fin<bool>>(() => Try.lift<bool>(() => frame.Retain().Match(Some: borrowed => {
            using CameraFrame owned = borrowed;
            return Presented(picture, viewport, unit, pass, placement, owned, resident.Depth).Map(static _ => true);
        }, None: static () => Fin.Succ(false))).Run()).Bind(result => result.Match(
            Succ: drawn => IO.pure(Conversions.Present(drawn, frame)),
            Fail: error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))) >> resident.Changed(frames => {
                CameraPicture.FrameKey key = picture.Frame;
                Frame held = frames[key];
                return frames.AddOrUpdate(key, held.Fallback.IsSome ? held with { Fallback = None } : held with { Result = Some(Fin.Fail<CameraFrame>(error)) });
            }) >> IO.pure(Option<CameraFrame>.None)));

    private static Option<CameraSample> Sample(Guid viewport, Seq<CameraPicture> drawn, CameraPicture.Placement placement, bool single, Option<CameraFrame> shown)
        => from frame in shown
           where single && drawn.Count is 1 && drawn[0] is { Projection: PictureProjection.Matched, Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true }
           let sample = new CameraSample(viewport, drawn[0].Frame, frame.Tones.Map(field => field with { Bounds = placement.Located })) {
               Surface = frame.ColorSpace.Map(colors => (frame.Texture, colors, placement.Surface)),
           }
           where sample.Tones.IsSome || sample.Surface.IsSome
           select sample;

    private IO<Unit> Status(Seq<CameraPicture> batch, Resident resident)
        => ready.SwapMaybeIO(prior => {
            HashMap<CameraPicture.FrameKey, Frame> frames = resident.Frames.Value;
            return resident.Request.Coordinated && frames.Values.Any(static held => held.Result.IsNone) ? None : Readiness(prior, batch, frames);
        }).Map(unit);

    private static Option<HashMap<CameraPicture.FrameKey, bool>> Readiness(HashMap<CameraPicture.FrameKey, bool> prior, Seq<CameraPicture> batch,
        HashMap<CameraPicture.FrameKey, Frame> frames) {
        var results = batch.Choose(picture => picture.Unavailable.Bind(_ => frames.Find(picture.Frame).Bind(static held => held.Result)).Map(result =>
            (Key: picture.Frame, Ready: result.IsSucc))).Strict();
        HashSet<CameraPicture.Track> tracks = toHashSet(results.Map(static row => row.Key.Track));
        HashMap<CameraPicture.FrameKey, bool> next = prior.Filter((key, _) => !tracks.Contains(key.Track) || frames.ContainsKey(key)).AddOrUpdateRange(results);
        return Conversions.Present(next != prior, next);
    }

    private static IO<Unit> RedrawFor(RhinoView view, PictureProjection projection)
        => projection.Flat ? IO.lift(view.RedrawOverlays) : IO.lift(view.Redraw);

    private static IO<Unit> Retire(Seq<Page> pages)
        => IO.lift(() => pages.Iter(static page => ignore(Session.StartAsync(page.Loading.Release.Ensuring(page.Resident.Release), nameof(CameraPicture)))));

    private static Option<CameraPose> Viewed(RhinoViewport viewport) {
        using ViewportInfo current = new(viewport);
        return CameraPose.Of(current).ToOption();
    }

    private sealed record Pass(MetalFrame Frame, IMTLRenderCommandEncoder Encoder, IMTLCommandQueue Queue, ViewportPresenter Presenter, NativeHandle Device) {
        internal PresentTarget Target => new(Frame.ColorFormats.First, Frame.ColorFormats.Second, Frame.DepthFormat, Frame.StencilFormat, Frame.SampleCount, Blend: true);
    }

    private static IO<Resident> Opened(Request request)
        => (from environment in IO.env
            from depth in request.Depth.Traverse(static read => Scopes.Acquired(read
                | @catch(static error => !error.IsCancellation, static _ => IO.pure(Option<TextureLease>.None)))).As()
            select new Resident(request, environment.Resources, depth.Flatten()))
            .Bind(static resident => Scopes.Acquired(IO.pure(resident), static held => IO.lift(held.DisposeFrames)));

    private static IO<Unit> Carry(Resident resident, Option<Resident> prior, bool standIns)
        => prior.Map(held => IO.lift(() => held.Reused(resident.Request, standIns))
            .Bind(offered => resident.Changed(_ => offered)).Uninterrupted).IfNone(unitIO);

    private static Seq<CameraPicture> Pending(Seq<CameraPicture> batch, Resident resident)
        => toSeq(batch.DistinctBy(static picture => picture.Frame)).Filter(picture => !resident.Frames.Value[picture.Frame].Result.IsSome).Strict();

    private static IO<Unit> Load(CameraPicture picture, Resident resident, IO<Unit> progress)
        => (Rendered(picture, resident.Request).Scoped(resident.Resources).RetryWhile(picture.Retry, static error => !error.IsCancellation)
                .Map<Fin<CameraFrame>>(static frame => frame)
            | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))).Map<Fin<CameraFrame>>(_ => error)))
            .Bind(result => resident.Changed(frames => frames.AddOrUpdate(picture.Frame, frames[picture.Frame] with { Result = Some(result) }))) >> progress;

    private static IO<CameraFrame> Rendered(CameraPicture picture, Request request)
        => (from frame in Scopes.Acquired(IO.lift(() => picture.Render(request.Size)).Bind(identity))
            from drawable in IO.lift(Fault.Unless(frame.Texture.Texture.Supports(request.Device, MTLTextureUsage.ShaderRead), RhinoReason.Unsupported, frame.Texture.Shape))
            select frame).BracketFail();

    private static Option<UnitRect> Snapped(Option<UnitRect> clip, Vector2 grid)
        => clip.Map(crop => new UnitRect(
            UnitPoint.Clamped(Vector2.Round(crop.Low.Vector * grid) / grid),
            UnitPoint.Clamped(Vector2.Round(crop.High.Vector * grid) / grid)));

    private static Fin<Unit> Presented(CameraPicture picture, RhinoViewport viewport, LengthUnit unit, Pass pass, CameraPicture.Placement placement, CameraFrame frame, Option<TextureLease> depth) {
        IMTLTexture source = frame.Texture.Reading(pass.Queue);
        Option<IMTLTexture> under = depth.Map(held => held.Reading(pass.Queue));
        Option<(ColorMetadata Source, ColorMetadata Destination)> mapping = frame.ColorSpace.Filter(static space => space.IsSrgb).Map(static _ => (s_srgb, s_srgb));
        Option<HalfPlane> cut = picture.Side.Map(static edge => new HalfPlane(edge, LineSide.Left));
        return picture.Projection switch {
            PictureProjection.Matched or PictureProjection.Screen => Flat(),
            PictureProjection.Standing => Projected(None),
            PictureProjection.Worn worn => Projected(Some(worn)),
        };

        Fin<Unit> Flat() {
            pass.Encoder.SetViewport(placement.Picture);
            try {
                return pass.Presenter.Draw(pass.Encoder, pass.Target, source, picture.Opacity, halfPlane: cut,
                    clip: picture.FrameGroup.IsSome ? picture.Clip : Snapped(picture.Clip, new Vector2((float)placement.Picture.Width, (float)placement.Picture.Height)), color: mapping);
            } finally {
                pass.Encoder.SetViewport(placement.Region);
            }
        }

        Fin<Unit> Projected(Option<PictureProjection.Worn> worn)
            => from camera in picture.Camera.Imaging
               let metersPerUnit = LengthUnit.Scale(unit, in LengthUnit.Meters)
               let worldToClip = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Clip) * Transform.Scale(Point3d.Origin, 1d / metersPerUnit)
               let metal = Transform.Identity with { M22 = -0.5d, M23 = 0.5d }
               let grid = worn.Map(static held => (Columns: held.GridWidth, Rows: held.GridHeight, Jump: held.JumpThreshold, Fallback: held.FallbackOpacity))
                   .IfNone((1, 1, 0f, 1f))
               from drawn in pass.Presenter.DrawProjected(pass.Encoder, pass.Target, source, under,
                   new ProjectedFrame(MemoryMarshal.Cast<float, Matrix4x4>((metal * worldToClip).ToFloatArray(rowDominant: false))[0],
                       camera, (float)(picture.Camera.TargetDepth * LengthUnit.Scale(picture.Camera.Unit, in LengthUnit.Meters)), grid.Columns, grid.Rows, grid.Jump),
                   picture.Opacity * (under.IsNone ? grid.Fallback : 1f), halfPlane: cut,
                   clip: Snapped(picture.Clip, new Vector2(picture.Camera.Pixels.Width, picture.Camera.Pixels.Height)), color: mapping)
               select drawn;
    }
}
