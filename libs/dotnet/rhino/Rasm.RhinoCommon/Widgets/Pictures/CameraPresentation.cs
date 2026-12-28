using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class CameraPresentation(
    Atom<Seq<CameraPicture>> pictures,
    Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> ready,
    RhinoDoc document,
    Ref<HashMap<uint, CameraSample>> samples,
    Tolerances tolerances,
    EnvIO scope,
    Func<CameraPresentation.SlotKey, IO<Unit>, IO<Unit>> progressed) {
    internal readonly record struct SlotKey(uint View, Guid Viewport, NativeHandle Device, CameraPicture.Slot Slot);

    private readonly record struct VisibleFrame(CameraPicture.FrameKey Source, CameraFrame Frame);
    private readonly record struct Submitted(VisibleFrame Visible, Option<CameraAperture> Aperture);
    private readonly record struct CropKey(SlotKey Page, CameraPicture.Track Track,
        Option<(object Identity, int Primitive)> Site, Option<DisplayIdentity.Site> Occurrence, Option<object> Instance = default) {
        internal static CropKey Of(SlotKey page, CameraPicture picture)
            => new(page, picture.Frame.Track, picture.Site, picture.Occurrence.Map(static at => DisplayIdentity.Site.Of(at.Part)));
    }

    private sealed record Request(CameraPicture.Slot Slot, HashSet<CameraPicture.FrameKey> Content, Size Size, NativeHandle Device) {
        internal Option<IO<Option<CameraFrame>>> Depth => Slot.Projection is PictureProjection.Worn worn ? Some(worn.Depth) : None;
    }

    private sealed record Frame(Option<VisibleFrame> Fallback, Option<Fin<CameraFrame>> Result) {
        internal static Frame Pending { get; } = new(None, None);
        internal Option<CameraFrame> Exact => Result.Bind(static found => found.ToOption());
        internal Seq<CameraFrame> Leases => Fallback.Map(static held => held.Frame).ToSeq() + Exact.ToSeq();
    }

    private sealed record Resident(Request Request, Resources Resources) {
        internal Ref<HashMap<CameraPicture.FrameKey, Frame>> Frames { get; } = Ref(toHashMap(Request.Content.Map(static key => (key, Frame.Pending))));
        internal Ref<Option<CameraFrame>> Depth { get; } = Ref(Option<CameraFrame>.None);

        internal Ref<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> Availability { get; } = Ref(HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>());

        private static Seq<CameraFrame> Leases(HashMap<CameraPicture.FrameKey, Frame> frames) => toSeq(frames.Values).Bind(static held => held.Leases);

        internal IO<Unit> Changed(Func<HashMap<CameraPicture.FrameKey, Frame>, HashMap<CameraPicture.FrameKey, Frame>> next)
            => atomicIO(() => (Prior: Frames.Value, Next: Frames.Swap(next))).Bind(change =>
                IO.lift(() => toSeq(Leases(change.Prior).Except<CameraFrame>(Leases(change.Next), System.Collections.Generic.ReferenceEqualityComparer.Instance))
                    .Iter(static frame => frame.Dispose()))).Uninterrupted;

        internal void DisposeFrames() => Leases(Frames.Value).Iter(static frame => frame.Dispose());

        internal HashMap<CameraPicture.FrameKey, VisibleFrame> Shown(HashMap<CameraPicture.FrameKey, Frame> frames) {
            bool waiting = Request.Slot.Grouped && frames.Values.Any(static frame => frame.Exact.IsNone);
            bool fallback = waiting && frames.Values.All(static frame => frame.Fallback.IsSome);
            return waiting && !fallback && frames.Values.Any(static frame => frame.Result.IsNone) ? []
                : toHashMap(toSeq(frames.AsIterable()).Choose(row => (fallback ? row.Value.Fallback
                    : row.Value.Exact.Map(frame => new VisibleFrame(row.Key, frame)) | row.Value.Fallback.Filter(_ => !Request.Slot.Grouped))
                    .Map(frame => (row.Key, frame))));
        }

        internal HashMap<CameraPicture.FrameKey, Frame> Reused(Request next, HashSet<CameraPicture.FrameKey> visible) {
            HashMap<CameraPicture.FrameKey, Frame> prior = Frames.Value;
            bool sameSize = Request.Size == next.Size;
            HashMap<CameraPicture.FrameKey, VisibleFrame> shown = Shown(prior.Filter((key, _) => visible.Any(key.CanStandInFor)));
            HashSet<CameraPicture.Track> unique = toHashSet(toSeq(next.Content).AsEnumerable().CountBy(static key => key.Track)
                .Where(static row => row.Value is 1).Select(static row => row.Key));
            HashMap<CameraPicture.Track, VisibleFrame> standInByTrack = toHashMap(toSeq(shown.Values.GroupBy(static frame => frame.Source.Track))
                .Choose(group => unique.Contains(group.Key) && toSeq(group) is [var only] ? Some((group.Key, only)) : None));
            Seq<(CameraPicture.FrameKey Key, Option<CameraFrame> Exact)> candidates = toSeq(next.Content).Map(key => (Key: key,
                Exact: prior.Find(key).Filter(_ => sameSize).Bind(static row => row.Exact).Bind(static held => held.Retain()))).Strict();
            bool keepGroup = next.Slot.Grouped && candidates.Exists(static row => row.Exact.IsNone);
            return toHashMap(candidates.Map(row => (row.Key, new Frame(
                keepGroup || row.Exact.IsNone ? (shown.Find(row.Key).Filter(held => held.Source == row.Key) | standInByTrack.Find(row.Key.Track))
                    .Filter(held => held.Source.CanStandInFor(row.Key)).Bind(static held => held.Frame.Retain().Map(frame => held with { Frame = frame }))
                    : None, row.Exact.Map<Fin<CameraFrame>>(static held => held)))));
        }
    }

    private sealed record Page(Owned<Resident> Resident, Owned<Unit> Loading);

    private sealed record Layer(CameraPicture.Placement Placement, Resident Resident, HashMap<CameraPicture.FrameKey, VisibleFrame> Frames);

    private sealed record Pass(IMTLRenderCommandEncoder Encoder, FramePresenter Presenter, NativeHandle Device, PassAttachments Attachments, MetalFrameInfo Facts);

    private static readonly ColorMetadata s_viewport = ColorMetadata.FromContent(new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Srgb));

    private readonly Ref<HashMap<SlotKey, Page>> _pages = Ref(HashMap<SlotKey, Page>());
    private readonly Ref<HashMap<CameraPicture.ReadinessKey, uint>> _outside = Ref(HashMap<CameraPicture.ReadinessKey, uint>());
    private readonly Atom<HashMap<NativeHandle, MetalRenderer>> _renderers = Atom(HashMap<NativeHandle, MetalRenderer>());
    private readonly Atom<HashMap<CropKey, (TimeProvider Clock, TimingCurve Curve, Morph<UnitRect> Motion, NodaTime.Duration Viewed)>> _clips
        = Atom(HashMap<CropKey, (TimeProvider, TimingCurve, Morph<UnitRect>, NodaTime.Duration)>());

    internal static IO<Ref<HashMap<uint, CameraSample>>> Shown(
        Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> ready, RhinoDoc document)
        => from scope in IO.env
           from tolerances in Tolerances.Read(document)
           from samples in IO.lift(static () => Ref(HashMap<uint, CameraSample>()))
           from progressed in MainLoop.Mailbox<SlotKey, IO<Unit>>(static rows => Calls.Each(toSeq(rows.Values)).Map(unit).OnMainThread)
           from enabled in new CameraPresentation(pictures, ready, document, samples, tolerances, scope, progressed).Enabled
           select samples;

    private IO<Unit> Enabled
        => Scopes.Released((_pages.Exchange(static _ => []).Map(unit) >> Observations(static (_, _) => true)).OnMainThread)
            >> new ViewConduit {
                PostDrawObjects = [new(args => Draw(args, DrawFrameStages.PostDrawObjects))],
                DrawForeground = [new(args => Draw(args, DrawFrameStages.DrawForeGround))],
                DrawOverlay = [new(args => Draw(args, DrawFrameStages.DrawOverlay))],
            }.Enable(new Redraw.Overlays())
            >> HostEvent.Of(pictures).Within(_ => pictures.ValueIO.Bind(Trimmed).OnMainThread)
            >> HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
                .Within(args => Trim(key => key.View == args.View.RuntimeSerialNumber, pictures.Value, Some(args.View.RuntimeSerialNumber)).OnMainThread);

    // --- [RETENTION]

    private static CameraPicture.Slot Batch(CameraPicture picture)
        => picture.FrameGroup.IsSome ? picture.Batch : picture.Batch with { Id = (picture.Identity, picture.SnapCropToPixels, picture.MaximumPixels) };

    private IO<Unit> Trimmed(Seq<CameraPicture> current) {
        ILookup<CameraPicture.Slot, CameraPicture> slots = current.ToLookup(Batch);
        return Trim(key => !slots[key.Slot].Any(picture => picture.ActiveIn(Some(key.Viewport))), current);
    }

    private IO<Unit> Trim(Func<SlotKey, bool> removed, Seq<CameraPicture> current, Option<uint> closing = default)
        => from prior in _pages.Exchange(held => held.Filter((key, _) => !removed(key)))
           from retired in Retire(toSeq(prior.Filter((key, _) => removed(key)).Values))
           let alive = toHashSet(toSeq(_pages.Value.Keys).Map(static key => (key.View, key.Viewport, key.Slot)))
           let moving = current.Filter(static picture => picture.Transition.Exists(static transition => transition.Curve.Animates)).ToLookup(Batch)
           from eased in _clips.SwapIO(held => held.Filter((key, _) => !removed(key.Page) && moving[key.Page.Slot].Any(picture =>
               CropKey.Of(key.Page, picture) == (key with { Instance = None })
               && key.Instance.ForAll(instance => picture.Occurrence.Exists(at => ReferenceEquals(instance, at.Part.Identity))))))
           from forgotten in Status(closing: closing)
           from pruned in Observations((view, sample) => !current.Exists(picture => sample.Source.CanStandInFor(picture.Frame)
               && picture is { Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true } && alive.Contains((view, sample.Viewport, Batch(picture)))))
           select unit;

    private IO<Unit> Observations(Func<uint, CameraSample, bool> removed, Option<(uint View, CameraSample Sample)> offered = default)
        => (from retained in IO.lift(() => offered.Map(static row => (row.View, Sample: row.Sample.Retained())))
            from retired in atomicIO(() => {
                HashMap<uint, CameraSample> prior = samples.Value;
                if (retained.Exists(row => prior.Find(row.View).Exists(row.Sample.SamePresentation))) return retained.Map(static row => row.Sample).ToSeq();
                HashMap<uint, CameraSample> dropped = prior.Filter(removed);
                if (retained.IsSome || !dropped.IsEmpty)
                    _ = samples.Swap(held => retained.Match(row => held.AddOrUpdate(row.View, row.Sample), () => held.RemoveRange(dropped.Keys)));
                return toSeq(dropped.Values);
            })
            from released in IO.lift(() => retired.Iter(static sample => sample.Dispose()))
            select unit).Uninterrupted;

    private static IO<Unit> Retire(Seq<Page> pages)
        => IO.lift(() => pages.Iter(static page => ignore(Session.StartAsync(page.Loading.Release.Ensuring(page.Resident.Release), nameof(CameraPicture)))));

    // --- [DRAWING]

    private void Draw(DrawEventArgs args, DrawFrameStages stage) {
        if (args.Viewport is not { } viewport) return;
        RhinoView? view = viewport.ParentView;
        DisplayPipeline pipeline = args.Display;
        bool complete = pipeline.IsCapturing;
        if (stage == (complete ? DrawFrameStages.DrawOverlay : DrawFrameStages.DrawForeGround) || (!complete && view is null)
            || (args.RhinoDoc ?? view?.Document)?.RuntimeSerialNumber != document.RuntimeSerialNumber) return;
        Seq<CameraPicture> adopted = pictures.Value;
        LengthUnit unit = Viewports.Units(document, viewport);
        bool metal = pipeline.Technology is DisplayTechnology.Metal;
        Seq<CameraPicture> active = metal ? Visible(adopted, pipeline, viewport, view, unit, stage, complete) : [];
        IO<Unit> absent = complete || view is null ? unitIO
            : MetalFrame.Read(pipeline, tolerances.Absolute).Bind(facts => facts.Viewport != viewport.Id || facts.Auxiliary || facts.ViewCapture || facts.Printing || facts.RequiresCompleteDraw
                ? unitIO : Outdated(view.RuntimeSerialNumber, viewport.Id, stage) >> Sampled(viewport, view, stage, None)
                    >> Apertures(adopted, pipeline, stage, [])
                    >> (metal && active.IsEmpty ? Status(Some((view.RuntimeSerialNumber, viewport.Id, stage, pipeline))) : unitIO));
        _ = Session.Run(active switch {
            [] => absent,
            _ => IO.lift(environment => new DrawState { DepthMode = Conversions.Present(stage == DrawFrameStages.PostDrawObjects, DepthMode.Neutral) }.Around(
                    _ => MetalFrame.Draw(args, tolerances.Absolute,
                        frame => Paint(pipeline, viewport, frame, view, unit, active, stage).Bracket().RunSafe(environment)))(pipeline))
                | @catch(static error => error.Only(RhinoReason.Unsupported) || error.Only(RhinoReason.Missing), _ => absent),
        });
    }

    private Seq<CameraPicture> Visible(Seq<CameraPicture> adopted, DisplayPipeline pipeline, RhinoViewport viewport, RhinoView? view, LengthUnit unit, DrawFrameStages stage, bool complete) {
        Guid id = viewport.Id;
        uint? window = view?.RuntimeSerialNumber;
        Seq<CameraPicture> active = adopted.Filter(picture => picture.Opacity > 0f && (!complete || picture.Output)
            && picture.Occurrence.Bind(static at => at.Part.Viewport).ForAll(target => target == id)
            && picture.Serves?.Invoke(pipeline) is not false && picture.Projection switch {
                PictureProjection.Matched matched => stage != DrawFrameStages.PostDrawObjects && matched.Viewport.ForAll(target => target == id),
                PictureProjection.Screen screen => stage != DrawFrameStages.PostDrawObjects && window == screen.View && view?.MainViewport.Id == id,
                PictureProjection.Standing or PictureProjection.Worn => stage == DrawFrameStages.PostDrawObjects,
            }).Strict();
        Option<CameraPose> matched = active.Exists(static picture => picture.Projection is PictureProjection.Matched) ? Viewed(viewport) : None;
        return active.Filter(picture => picture.Projection is not PictureProjection.Matched || matched.Exists(current => picture.Camera.In(unit).Pose.Matches(current, tolerances)))
            .Strict();
    }

    private static IO<Unit> Apertures(Seq<CameraPicture> adopted, DisplayPipeline pipeline, DrawFrameStages stage,
        Seq<(Func<DisplayPipeline, DrawFrameStages, Seq<CameraAperture>, IO<Unit>> Publish, CameraAperture Aperture)> drawn)
        => adopted.Filter(picture => picture.Projection.Flat == (stage == DrawFrameStages.DrawOverlay))
            .Choose(static picture => Optional(picture.Published)).Distinct()
            .IterM(publish => publish(pipeline, stage, drawn.Filter(row => row.Publish == publish).Map(static row => row.Aperture).Strict()));

    private IO<Unit> Paint(DisplayPipeline pipeline, RhinoViewport viewport, MetalFrame frame, RhinoView? view, LengthUnit unit, Seq<CameraPicture> active, DrawFrameStages stage) {
        MetalFrameInfo facts = frame.Facts;
        IMTLRenderCommandEncoder encoder = frame.Encoder;
        NativeHandle device = frame.Device.Handle;
        PassAttachments attachments = new([facts.ColorFormats.First, facts.ColorFormats.Second], facts.DepthFormat, facts.StencilFormat, facts.SampleCount);
        return facts.Viewport != viewport.Id || facts.Auxiliary ? unitIO
            : _renderers.Value.Find(device).Match(Some: IO.pure, None: () => Rendering(device))
                .Bind(renderer => Passed(pipeline, viewport, view, unit, active, stage, new Pass(encoder, renderer.Presenter, device, attachments, facts)));
    }

    private IO<MetalRenderer> Rendering(NativeHandle handle)
        => Scopes.Owned(Scopes.Acquired(Calls.Of(() => Runtime.GetINativeObject<IMTLDevice>(handle, owns: false)))
                .Bind(static retained => use(MetalRenderer.For(retained))))
            .Scoped(Some(scope))
            .Bind(held => _renderers.SwapIO(cache => cache.TryAdd(handle, held.Value))
                .Bind(cache => ReferenceEquals(cache[handle], held.Value) ? IO.pure(held.Value) : held.Release.Map(_ => cache[handle])));

    private IO<Unit> Passed(DisplayPipeline pipeline, RhinoViewport viewport, RhinoView? view, LengthUnit length, Seq<CameraPicture> active, DrawFrameStages stage, Pass pass) {
        Option<RhinoView> live = Optional(view).Filter(_ => !pass.Facts.RequiresCompleteDraw && !pass.Facts.Printing && !pass.Facts.ViewCapture);
        Rectangle logical = viewport.Bounds;
        Guid id = pass.Facts.Viewport;
        return from retired in live.Map(window => Outdated(window.RuntimeSerialNumber, id, stage, Some(pass.Device), active)).IfNone(unitIO)
               from animated in live.Map(window => Animated(window.RuntimeSerialNumber, id, pass.Device, active))
                   .IfNone(() => IO.pure((Pictures: active, Moving: false)))
               from layers in animated.Pictures.AsEnumerable().Index().GroupBy(static row => Batch(row.Item)).MapM(Located)
               let members = toSeq(layers.Flatten().OrderBy(static row => row.Order)).Strict()
               from painted in members.MapM(row => Painting(length, pass, row.Layer, row.Picture, row.Frame, row.Mask))
               from saved in live.Map(window => Current(
                   Apertures(active, pipeline, stage, members.Zip(painted).Choose(row =>
                       from publish in Optional(row.First.Picture.Published)
                       from submitted in row.Second
                       from aperture in submitted.Aperture
                       select (publish, aperture)).Strict())
                   >> Current(Sampled(viewport, window, stage, members is [var member]
                       ? Sample(id, animated.Pictures, member.Layer.Placement, painted.Head.Flatten().Map(static result => result.Visible)) : None))
                       >> Status(Some((window.RuntimeSerialNumber, id, stage, pipeline)))
                   >> when(animated.Moving, MainLoop.Post(RedrawFor(window.RuntimeSerialNumber, active[0].Projection))).As())).IfNone(unitIO)
               select unit;

        IO<Unit> Current(IO<Unit> work)
            => IO.lift(() => active[0].Serves?.Invoke(pipeline) is not false).Bind(current => when(current, work).As());

        IO<Seq<(int Order, CameraPicture Picture, Layer Layer, VisibleFrame Frame, (UnitRect Clip, Seq<UnitPoint> Coverage) Mask)>> Located(
            IGrouping<CameraPicture.Slot, (int Index, CameraPicture Item)> group) {
            Seq<CameraPicture> batch = toSeq(group.Select(static row => row.Item)).Strict();
            Option<CameraPicture.Placement> framed = batch[0].Framed(pass.Facts, length, logical, batch);
            Seq<(int Index, CameraPicture Item, (UnitRect Clip, Seq<UnitPoint> Coverage) Mask)> visible = toSeq(group).Choose(row => framed.Bind(placement => placement.ClipFor(row.Item))
                .Map(mask => (row.Index, row.Item, Mask: mask))).Strict();
            return framed.Filter(_ => !visible.IsEmpty).Map(placement =>
                Placed(id, view, live, live.IsSome ? batch : visible.Map(static row => row.Item), visible.Map(static row => row.Item), pass.Device, placement)
                    .Map(layer => visible.Choose(row => layer.Frames.Find(row.Item.Frame).Map(frame => (row.Index, row.Item, layer, frame, row.Mask))).Strict()))
                .IfNone(() => live.Bind(window => _pages.Value.Find(new SlotKey(window.RuntimeSerialNumber, id, pass.Device, group.Key)))
                    .Map(static page => page.Resident.Value.Availability.Exchange(static _ => []).Map(unit)).IfNone(unitIO)
                    .Map(_ => Seq<(int, CameraPicture, Layer, VisibleFrame, (UnitRect, Seq<UnitPoint>))>()));
        }
    }

    private IO<Unit> Outdated(uint view, Guid viewport, DrawFrameStages stage, Option<NativeHandle> device = default, Seq<CameraPicture> active = default) {
        HashSet<CameraPicture.Slot> wanted = toHashSet(active.Map(Batch));
        return when(_pages.Value.Keys.Any(OutdatedKey) || _clips.Value.Keys.Any(key => OutdatedKey(key.Page)), Trim(OutdatedKey, pictures.Value)).As();

        bool OutdatedKey(SlotKey key) => key.View == view && key.Viewport == viewport
            && stage == (key.Slot.Projection.Flat ? DrawFrameStages.DrawOverlay : DrawFrameStages.PostDrawObjects)
            && (device != Some(key.Device) || !wanted.Contains(key.Slot));
    }

    private IO<Unit> Sampled(RhinoViewport viewport, RhinoView? view, DrawFrameStages stage, Option<CameraSample> sample)
        => view is not null && view.ActiveViewportID == viewport.Id && stage == DrawFrameStages.DrawOverlay
            ? Observations((serial, _) => serial == view.RuntimeSerialNumber, sample.Map(found => (view.RuntimeSerialNumber, found)))
            : unitIO;

    private IO<(Seq<CameraPicture> Pictures, bool Moving)> Animated(uint view, Guid viewport, NativeHandle device, Seq<CameraPicture> active) {
        Seq<CameraPicture> timed = active.Filter(static picture => picture.Transition.Exists(static transition => transition.Curve.Animates)).Strict();
        if (timed.IsEmpty) return IO.pure((active, false));
        if (AppKit.NSWorkspace.SharedWorkspace.AccessibilityDisplayShouldReduceMotion)
            return _clips.SwapIO(static _ => []).Map(_ => (active, false));

        HashMap<TimeProvider, NodaTime.Duration> clocks = toHashMap(timed.Choose(static picture => picture.Transition.Map(static transition => transition.Clock))
            .Distinct().Map(static clock => (clock, NodaTime.Duration.FromTimeSpan(clock.GetElapsedTime(0L)))));
        HashSet<CropKey> repeated = toHashSet(timed.AsEnumerable().CountBy(Site).Where(static row => row.Value > 1).Select(static row => row.Key));
        CropKey Site(CameraPicture picture) => CropKey.Of(new SlotKey(view, viewport, device, Batch(picture)), picture);
        CropKey Key(CameraPicture picture) {
            CropKey key = Site(picture);
            return repeated.Contains(key) ? key with { Instance = picture.Occurrence.Map(static at => at.Part.Identity) } : key;
        }

        HashSet<CropKey> unique = toHashSet(timed.AsEnumerable().CountBy(Key).Where(static row => row.Value is 1).Select(static row => row.Key));
        return from pruned in _clips.SwapMaybeIO(held => repeated.IsEmpty ? None
                   : Some(held.Filter((key, _) => !repeated.Contains(key with { Instance = None }) || unique.Contains(key))))
               from rows in active.MapM(Eased)
               select (rows.Map(static row => row.Picture).Strict(), rows.Exists(static row => row.Moving));

        IO<(CameraPicture Picture, bool Moving)> Eased(CameraPicture picture)
            => (from transition in picture.Transition
                where transition.Curve.Animates
                let key = Key(picture)
                where unique.Contains(key)
                let now = clocks[transition.Clock]
                let target = picture.Clip.IfNone(UnitRect.Unit)
                select _clips.SwapIO(held => held.AddOrUpdate(key, (transition.Clock, transition.Curve, held.Find(key)
                    .Map(prior => ReferenceEquals(prior.Clock, transition.Clock)
                        ? prior.Motion.Retargeted(target, now, transition.Curve, retime: prior.Curve != transition.Curve)
                        : prior.Motion.Retargeted(target, prior.Viewed, transition.Curve, retime: true) with { Start = now })
                    .IfNone(() => new Morph<UnitRect>(target, target, now, transition.Curve)), now)))
                    .Map(held => held[key].Motion).Map(motion => !motion.Settled(now)
                        ? (picture with { Clip = Some(motion.At(now)) }, true) : (picture, false)))
                .IfNone(() => IO.pure((picture, false)));
    }

    private IO<Layer> Placed(Guid viewport, RhinoView? view, Option<RhinoView> live, Seq<CameraPicture> drawn, Seq<CameraPicture> visible, NativeHandle device,
        CameraPicture.Placement placement) {
        CameraPicture lead = drawn[0];
        Request request = new(Batch(lead), toHashSet(drawn.Map(static picture => picture.Frame)), placement.Size, device);
        HashSet<CameraPicture.FrameKey> needed = toHashSet(visible.Map(static picture => picture.Frame));
        Option<SlotKey> slot = Optional(view).Map(held => new SlotKey(held.RuntimeSerialNumber, viewport, device, request.Slot));
        Option<Resident> prior = slot.Bind(_pages.Value.Find).Map(static page => page.Resident.Value);
        IO<Resident> resident = slot.Filter(_ => live.IsSome).Match(
            Some: key => prior.Filter(held => held.Request == request).Map(IO.pure)
                .IfNone(() => Begin(key, drawn, needed, request)),
            None: () => from opened in Opened(request)
                        from carried in Carry(opened, prior, [])
                        from depth in ReadDepth(opened)
                        from loaded in Pending(drawn, opened).IterM(picture => Load(picture, opened, unitIO))
                        select opened);
        return from held in resident
               let frames = held.Frames.Value.Filter((key, _) => needed.Contains(key))
               let shown = held.Shown(frames)
               from pending in held.Availability.Exchange(_ => toHashMap(visible.Map(picture => (picture.ReadinessAt(Some(viewport)),
                   !shown.ContainsKey(picture.Frame) && frames[picture.Frame].Result.Exists(static result => result.IsFail)
                       ? CameraPicture.Availability.Failed : CameraPicture.Availability.Loading))))
               select new Layer(placement, held, shown);
    }

    private static IO<Option<Submitted>> Painting(LengthUnit unit, Pass pass, Layer layer, CameraPicture picture, VisibleFrame shown,
        (UnitRect Clip, Seq<UnitPoint> Coverage) mask)
        => from borrowed in Scopes.Acquired(IO.lift(shown.Frame.Retain))
           from result in borrowed.Traverse(frame => IO.lift(() => Presented(picture, unit, pass, layer.Placement, frame, layer.Resident.Depth.Value, mask.Clip))
               .Map(plane => new Submitted(shown with { Frame = frame },
                   layer.Placement.Aperture(picture, shown.Source, mask.Coverage, unit, pass.Facts.WorldToClip, pass.Facts.ClippingPlanes, plane)))).As()
               | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))).Map(_ => Option<Submitted>.None))
           let key = picture.ReadinessAt(Some(pass.Facts.Viewport))
           from published in layer.Resident.Availability.Exchange(held => held.AddOrUpdate(key,
               result.IsSome && !held.Find(key).Exists(static status => status is CameraPicture.Availability.Failed)
                   ? CameraPicture.Availability.Ready : CameraPicture.Availability.Failed))
           select result;

    private static Fin<bool> Presented(CameraPicture picture, LengthUnit unit, Pass pass, CameraPicture.Placement placement, CameraFrame frame,
        Option<CameraFrame> depth, UnitRect clip) {
        using CameraFrame? scene = depth.Bind(static held => held.Retain()).ValueUnsafe();
        PresentedPicture shown = new(frame.Texture, new PicturePlace.Sheet(placement.First, placement.Last)) {
            Opacity = picture.Opacity, Crop = Some(clip), Edge = picture.Side, Color = frame.ColorSpace.Bind(space => Encoded(space, frame.EdrHeadroom)).Map(static source => (source, s_viewport)),
        };
        return picture.Projection switch {
            PictureProjection.Matched or PictureProjection.Screen => Drawn(shown).Map(static _ => true),
            PictureProjection.Standing => Standing(1f),
            PictureProjection.Worn worn => Optional(scene).Match(
                Some: under => Viewed().Bind(view => Drawn(shown with {
                    Place = new PicturePlace.Worn(view, under.Texture, worn.GridWidth, worn.GridHeight, UnitsNet.Length.FromMeters(worn.JumpThreshold)),
                })).Map(static _ => false),
                None: () => Standing(worn.FallbackOpacity)),
        };

        Fin<Unit> Drawn(PresentedPicture placed)
            => pass.Presenter.Draw(new RenderEncoder(pass.Encoder), pass.Attachments, placed).Map(static resources => fun(resources.Dispose)());

        Fin<bool> Standing(float opacity)
            => Viewed().Bind(view => Drawn(shown with {
                Opacity = picture.Opacity * opacity,
                Place = new PicturePlace.Standing(view, UnitsNet.Length.FromMeters(picture.Camera.TargetDepth * LengthUnit.Scale(picture.Camera.Unit, in LengthUnit.Meters))),
            })).Map(_ => opacity > 0f);

        Fin<PictureView> Viewed()
            => from camera in picture.Camera.Imaging
               from world in pass.Facts.WorldToClip.ToFin(Fault.Of(RhinoReason.Missing, pass.Facts.Viewport))
               from sections in pass.Facts.MetalClipping
               let metersPerUnit = LengthUnit.Scale(in unit, in LengthUnit.Meters)
               let worldToClip = FrameScreenPort.RhinoToMetalClip * (world * Transform.Scale(Point3d.Origin, 1d / metersPerUnit))
               select new PictureView(MemoryMarshal.Cast<float, Matrix4x4>(worldToClip.ToFloatArray(rowDominant: false))[0], camera) { Sections = sections };
    }

    private static Option<ColorMetadata> Encoded(SKColorSpace space, float headroom)
        => from gamut in space.ToColorSpaceXyz() switch {
            var matrix when matrix == SKColorSpaceXyz.Srgb => Some(Gamut.StandardRgb),
            var matrix when matrix == SKColorSpaceXyz.DisplayP3 => Some(Gamut.DisplayP3),
            _ => Option<Gamut>.None,
        }
           from transfer in space.GammaIsLinear ? Some<Transfer>(new Transfer.Linear()) : Conversions.Present<Transfer>(space.GammaIsCloseToSrgb, Transfer.Gamma.Srgb)
           from color in ColorMetadata.Validated(new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(gamut, transfer)), headroom).ToOption()
           select color;

    private static Option<CameraSample> Sample(Guid viewport, Seq<CameraPicture> drawn, CameraPicture.Placement placement, Option<VisibleFrame> shown)
        => from visible in shown
           where placement.Support == UnitRect.Unit
               && drawn is [{ Projection: PictureProjection.Matched, Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true }]
           let frame = visible.Frame
           let sample = new CameraSample(viewport, visible.Source, frame.Tones.Map(field => field with { Bounds = placement.Located })) {
               Surface = frame.ColorSpace.Filter(_ => frame.EdrHeadroom <= 1f).Map(colors => (frame, colors, placement.Surface)),
           }
           where sample.Tones.IsSome || sample.Surface.IsSome
           select sample;

    private IO<Unit> Status(Option<(uint Window, Guid Viewport, DrawFrameStages Stage, DisplayPipeline Pipeline)> pass = default, Option<uint> closing = default)
        => from current in pictures.ValueIO
           let slots = current.ToLookup(Batch)
           let submitted = toHashMap(toSeq(_pages.Value.AsIterable()).Bind(page => {
               Option<Guid> viewport = Some(page.Key.Viewport);
               HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability> statuses = page.Value.Resident.Value.Availability.Value;
               return toSeq(slots[page.Key.Slot]).Filter(picture => picture.ActiveIn(viewport))
                   .Map(picture => picture.ReadinessAt(viewport)).Choose(key => statuses.Find(key).Map(status => (key, status)));
           }))
           let skipped = pass.ToSeq().Bind(draw => current
               .Filter(picture => picture.Projection.Flat == (draw.Stage == DrawFrameStages.DrawOverlay)
                   && picture.ActiveIn(Some(draw.Viewport)) && picture.Serves?.Invoke(draw.Pipeline) is not false)
               .Map(picture => picture.ReadinessAt(Some(draw.Viewport))).Filter(key => !submitted.ContainsKey(key))
               .Map(key => (key, draw.Window))).Strict()
           from outside in atomicIO(() => _outside.Swap(held => held.Filter((key, window) => closing != Some(window) && !submitted.ContainsKey(key)
               && current.Exists(picture => picture.ReadinessAt(key.Viewport) == key && picture.ActiveIn(key.Viewport))).AddOrUpdateRange(skipped)))
           let next = submitted.AddOrUpdateRange(outside.Map(static _ => CameraPicture.Availability.Outside).AsIterable())
           from published in ready.SwapMaybeIO(prior => Conversions.Present(next != prior, next))
           select unit;

    private IO<Unit> RedrawFor(uint serial, PictureProjection projection)
        => IO.lift(() => Viewports.Served(document, serial)).Bind(current => current.Map(view =>
            projection.Flat ? IO.lift(() => view.RedrawOverlays()).Map(unit) : IO.lift(view.Redraw)).IfNone(unitIO));

    private static Option<CameraPose> Viewed(RhinoViewport viewport) {
        using ViewportInfo current = new(viewport);
        return CameraPose.Of(current).ToOption();
    }

    // --- [LOADING]

    private IO<Resident> Begin(SlotKey key, Seq<CameraPicture> drawn, HashSet<CameraPicture.FrameKey> needed, Request request)
        => (from resident in Scopes.Owned(Opened(request))
            from attempt in Scopes.Owned(unitIO)
            let page = new Page(resident, attempt)
            from prior in _pages.Exchange(held => held.AddOrUpdate(key, page))
            from carried in Carry(resident.Value, prior.Find(key).Map(static held => held.Resident.Value), needed)
            from retired in Retire(prior.Find(key).ToSeq())
            from loading in Scopes.Forked(Loading(key, drawn, page, RedrawFor(key.View, key.Slot.Projection))
                | @catch(static error => !error.IsCancellation,
                    static error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))))).Scoped(Some(attempt.Scope))
            select resident.Value).Scoped(Some(scope));

    private IO<Unit> Loading(SlotKey key, Seq<CameraPicture> batch, Page page, IO<Unit> redraw) {
        Resident resident = page.Resident.Value;
        IO<Unit> publish = Current(key, page, redraw);
        return (resident.Request.Depth.Map(_ => ReadDepth(resident) >> MainLoop.Post(publish)).ToSeq()
            + Pending(batch, resident).Map(picture => Load(picture, resident, progressed(key, publish))))
            .MapM(static work => Scopes.Forked(work))
            .Bind(static forks => forks.IterM(static fork => fork.Await))
            .Bind(_ => MainLoop.Post(Current(key, page, resident.Changed(frames => !resident.Request.Slot.Grouped || frames.Values.All(static frame => frame.Exact.IsSome)
                ? frames.Map(static frame => frame with { Fallback = None }) : frames)
                >> redraw)));
    }

    private IO<Unit> Current(SlotKey key, Page page, IO<Unit> work)
        => IO.lift(() => _pages.Value.Find(key).Exists(held => ReferenceEquals(held, page))).Bind(current => when(current, work).As());

    private static IO<Resident> Opened(Request request)
        => IO.env.Bind(environment => Scopes.Acquired(IO.lift(() => new Resident(request, environment.Resources)), static held => IO.lift(held.DisposeFrames)));

    private static IO<Unit> ReadDepth(Resident resident)
        => resident.Request.Depth.Filter(_ => resident.Depth.Value.IsNone).Map(read =>
            (from offered in Scopes.Acquired(read | @catch(static error => !error.IsCancellation, static _ => IO.pure(Option<CameraFrame>.None)))
             let compatible = offered.Filter(scene => scene.Texture.Supports(resident.Request.Device, MTLTextureUsage.ShaderRead))
             from declined in IO.lift(() => offered.Filter(_ => compatible.IsNone).Iter(static scene => scene.Dispose()))
             from stored in resident.Depth.Exchange(_ => compatible)
             select unit).Scoped(resident.Resources)).IfNone(unitIO);

    private static IO<Unit> Carry(Resident resident, Option<Resident> prior, HashSet<CameraPicture.FrameKey> visible)
        => prior.Map(held =>
            (from offered in IO.lift(() => held.Reused(resident.Request, visible))
             from frames in resident.Changed(_ => offered)
             from depth in Scopes.Acquired(IO.lift(() => held.Depth.Value.Bind(static scene => scene.Retain())))
             from stored in resident.Depth.Exchange(_ => depth)
             select unit).Scoped(resident.Resources).Uninterrupted).IfNone(unitIO);

    private static Seq<CameraPicture> Pending(Seq<CameraPicture> batch, Resident resident)
        => toSeq(batch.DistinctBy(static picture => picture.Frame)).Filter(picture => !resident.Frames.Value[picture.Frame].Result.IsSome).Strict();

    private static IO<Unit> Load(CameraPicture picture, Resident resident, IO<Unit> progress)
        => (Rendered(picture, resident.Request).Scoped(resident.Resources).RetryWhile(picture.Retry, static error => !error.IsCancellation)
                .Map<Fin<CameraFrame>>(static frame => frame)
            | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))).Map<Fin<CameraFrame>>(_ => error)))
            .Bind(result => resident.Changed(frames => frames.AddOrUpdate(picture.Frame, frames[picture.Frame] with { Result = Some(result) }))) >> progress;

    private static IO<CameraFrame> Rendered(CameraPicture picture, Request request)
        => (from frame in Scopes.Acquired(IO.lift(() => picture.Render(request.Size)).Bind(identity))
            from drawable in IO.lift(Fault.Unless(frame.Texture.Supports(request.Device, MTLTextureUsage.ShaderRead), RhinoReason.Unsupported, (frame.Texture.PixelFormat, frame.Texture.Usage)))
            select frame).BracketFail();
}
