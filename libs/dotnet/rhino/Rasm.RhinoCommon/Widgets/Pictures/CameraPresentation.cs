using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CameraPresentation(RhinoDoc document, Tolerances tolerances, EnvIO scope, Func<CameraPresentation.SlotKey, IO<Unit>, IO<Unit>> progressed) {
    internal readonly record struct SlotKey(uint View, Guid Viewport, CameraPicture.Slot Slot, bool Complete);

    private readonly record struct VisibleFrame(CameraPicture.FrameKey Source, CameraFrame Frame);

    private sealed record Request(CameraPicture.Slot Slot, HashSet<CameraPicture.FrameKey> Content, Size Size, nint Device) {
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

        internal IO<Unit> DisposeFrames => IO.lift(() => Calls.Disposed(Leases(Frames.Value) + Depth.Value.ToSeq())).OnMainThread;

        internal IO<Unit> Changed(Func<HashMap<CameraPicture.FrameKey, Frame>, HashMap<CameraPicture.FrameKey, Frame>> next)
            => atomicIO(() => (Prior: Frames.Value, Next: Frames.Swap(next))).Bind(change =>
                IO.lift(() => Calls.Disposed(toSeq(Leases(change.Prior).Except<CameraFrame>(Leases(change.Next), System.Collections.Generic.ReferenceEqualityComparer.Instance)))))
                .Uninterrupted.OnMainThread;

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

        private static Seq<CameraFrame> Leases(HashMap<CameraPicture.FrameKey, Frame> frames) => toSeq(frames.Values).Bind(static held => held.Leases);
    }

    private sealed record Page(Owned<Resident> Resident, Owned<Unit> Loading);

    private readonly Ref<HashMap<SlotKey, Page>> _pages = Ref(HashMap<SlotKey, Page>());
    private readonly Ref<Seq<CameraPicture>> _pictures = Ref(Seq<CameraPicture>());

    internal Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> Ready { get; } = Atom(HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>());
    internal Ref<HashMap<uint, CameraSample>> Samples { get; } = Ref(HashMap<uint, CameraSample>());

    // --- [LIFECYCLE]

    internal static IO<CameraPresentation> Open(RhinoDoc document)
        => from scope in IO.env
           from tolerances in Tolerances.Read(document)
           from progressed in MainLoop.Mailbox<SlotKey, IO<Unit>>(static rows => rows.Values.RunEvery().OnMainThread)
           let opened = new CameraPresentation(document, tolerances, scope, progressed)
           from released in Scopes.Released(opened.Adopt([]).Map(unit).OnMainThread)
           from closed in HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
               .Within(args => {
                   uint serial = args.View.RuntimeSerialNumber;
                   return (opened.Trimmed(key => key.View == serial) >> opened.Sampled((view, _) => view == serial)).OnMainThread;
               })
           select opened;

    internal IO<bool> Adopt(Seq<CameraPicture> pictures) {
        ILookup<CameraPicture.Slot, CameraPicture> slots = pictures.ToLookup(static picture => picture.Batch);
        return from prior in _pictures.Exchange(_ => pictures)
               from trimmed in Trimmed(key => !slots[key.Slot].Any(picture => picture.ActiveIn(Some(key.Viewport))))
               from forgotten in Ready.SwapMaybeIO(held => {
                   HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability> kept = held.Filter((key, _) => pictures.Exists(picture => picture.ReadinessAt(key.Viewport) == key));
                   return Conversions.Present(kept.Count != held.Count, kept);
               })
               from pruned in Sampled((_, sample) => !pictures.Exists(picture => picture.Fills && sample.Source.CanStandInFor(picture.Frame)))
               select prior.Map(static picture => picture.Frame) != pictures.Map(static picture => picture.Frame);
    }

    internal IO<Unit> Unserved(Seq<CameraPicture> pictures)
        => Adopt(pictures).Bind(_ => pictures.Filter(static picture => picture.ActiveIn(None)).IterM(picture => Noted(picture, picture.ScopedViewport, CameraPicture.Availability.Failed)));

    internal bool ReadyIn(Guid viewport) => CameraPicture.ReadyIn(_pictures.Value, viewport, Ready.Value);

    private IO<Unit> Trimmed(Func<SlotKey, bool> removed)
        => _pages.Exchange(held => held.Filter((key, _) => !removed(key))).Bind(prior => Retire(toSeq(prior.Filter((key, _) => removed(key)).Values)));

    private static IO<Unit> Retire(Seq<Page> pages)
        => IO.lift(() => pages.Iter(static page => ignore(Session.StartAsync(page.Loading.Release.Ensuring(page.Resident.Release), nameof(CameraPicture)))));

    // --- [ANSWERS]

    [SupportedOSPlatform("macos")]
    internal unsafe IO<Option<(CameraFrame Picture, Option<CameraFrame> Depth)>> Answered(CameraPicture picture, rhino_picture_request asked)
        => Native.Pipeline((nint)asked.pipeline).Viewport is not { } viewport || (asked.frame is not null
            && (asked.frame->device is null || asked.frame->flags.HasFlag(rhino_frame_flags.auxiliary_pass)))
            ? IO.pure(Option<(CameraFrame, Option<CameraFrame>)>.None)
            : asked.frame is not null && (picture.Projection switch {
                PictureProjection.Matched matched => matched.Viewport.ForAll(viewport.Id.Equals)
                    && CameraView.Of(viewport, document).ToOption().Exists(current => picture.Camera.In(current.Unit).StandsWith(current, tolerances)),
                PictureProjection.Screen screen => viewport.ParentView is { } view && view.RuntimeSerialNumber == screen.View && view.MainViewport.Id == viewport.Id,
                PictureProjection.Standing or PictureProjection.Worn => true,
            }) ? Drawn(picture, viewport, *asked.pass, (*asked.frame).IsCapturing, (nint)asked.frame->device,
                new SKRect((float)asked.area.Min.X, (float)asked.area.Min.Y, (float)asked.area.Max.X, (float)asked.area.Max.Y))
                : Left(picture, viewport, moved: asked.frame is not null).Map(static _ => Option<(CameraFrame, Option<CameraFrame>)>.None);

    [SupportedOSPlatform("macos")]
    private IO<Option<(CameraFrame Picture, Option<CameraFrame> Depth)>> Drawn(CameraPicture picture, RhinoViewport viewport, rhino_frame_pass pass, bool capturing, nint device, SKRect area) {
        Option<Guid> id = Some(viewport.Id);
        Seq<CameraPicture> batch = _pictures.Value.Filter(held => held.Batch == picture.Batch && held.ActiveIn(id)).Strict();
        bool complete = viewport.ParentView is null || capturing;
        Size buffer = new(pass.framebuffer_width, pass.framebuffer_height);
        SlotKey key = new(viewport.ParentView?.RuntimeSerialNumber ?? 0u, viewport.Id, picture.Batch, complete);
        Request request = new(picture.Batch, toHashSet(batch.Map(static held => held.Frame)),
            picture.ExtentFor(new Vector2(area.Width, area.Height), buffer, batch, tiled: new Size(pass.frame_width, pass.frame_height) != buffer), device);
        return from resident in _pages.Value.Find(key).Map(static page => page.Resident.Value).Filter(held => held.Request == request).Map(IO.pure).IfNone(() => Begin(key, batch, request))
               let frames = resident.Frames.Value
               let shown = resident.Shown(frames).Find(picture.Frame)
               from noted in Noted(picture, id, shown.IsSome ? CameraPicture.Availability.Ready
                   : frames.Find(picture.Frame).Bind(static frame => frame.Result).Exists(static result => result.IsFail) ? CameraPicture.Availability.Failed : CameraPicture.Availability.Loading)
               from sampled in when(!complete && picture.Projection.Flat && viewport.ParentView?.ActiveViewportID == viewport.Id, Sampled((view, _) => view == key.View,
                   from visible in shown
                   where picture.Fills && _pictures.Value.Filter(held => held.Projection.Flat && held.ActiveIn(id)).Count is 1
                   from sample in Sample(viewport, pass, buffer, area, visible)
                   select (key.View, sample))).As()
               select shown.Map(visible => (visible.Frame, resident.Depth.Value));
    }

    private IO<Unit> Left(CameraPicture picture, RhinoViewport viewport, bool moved)
        => Noted(picture, Some(viewport.Id), CameraPicture.Availability.Outside)
            >> when(moved, Trimmed(key => key.Viewport == viewport.Id && key.Slot == picture.Batch)).As()
            >> Sampled((_, sample) => sample.Viewport == viewport.Id && sample.Source.CanStandInFor(picture.Frame));

    private IO<Unit> Noted(CameraPicture picture, Option<Guid> viewport, CameraPicture.Availability status) {
        CameraPicture.ReadinessKey key = picture.ReadinessAt(viewport);
        return Ready.SwapMaybeIO(prior => prior.Find(key) == Some(status) ? None : Some(prior.AddOrUpdate(key, status))).Map(unit);
    }

    // --- [SAMPLES]

    [SupportedOSPlatform("macos")]
    private static Option<CameraSample> Sample(RhinoViewport viewport, rhino_frame_pass pass, Size buffer, SKRect area, VisibleFrame visible)
        => from port in FrameScreenPort.Read(pass.screen_port)
           let region = new SKRect(port.Bounds.Left, port.Bounds.Top, port.Bounds.Right, port.Bounds.Bottom)
           where SKRect.Intersect(region, SKRect.Create(pass.frame_width, pass.frame_height)).Contains(area)
           let logical = viewport.Bounds
           let located = SKRect.Create(logical.Left + (area.Left - region.Left) * logical.Width / region.Width, logical.Top + (area.Top - region.Top) * logical.Height / region.Height,
               area.Width * logical.Width / region.Width, area.Height * logical.Height / region.Height)
           let surface = SKRect.Create((area.Left + pass.framebuffer_origin.X) / buffer.Width, (area.Top + pass.framebuffer_origin.Y) / buffer.Height, area.Width / buffer.Width, area.Height / buffer.Height)
           let frame = visible.Frame
           let sample = new CameraSample(viewport.Id, frame.Tones.Map(field => field with { Bounds = located })) {
               Source = visible.Source,
               Surface = frame.ColorSpace.Filter(_ => frame.EdrHeadroom <= 1f).Map(colors => (frame, colors, surface)),
           }
           where sample.Tones.IsSome || sample.Surface.IsSome
           select sample;

    private IO<Unit> Sampled(Func<uint, CameraSample, bool> removed, Option<(uint View, CameraSample Sample)> offered = default)
        => (from retained in IO.lift(() => offered.Map(static row => (row.View, Sample: row.Sample.Retained())))
            from retired in atomicIO(() => {
                HashMap<uint, CameraSample> prior = Samples.Value;
                if (retained.Exists(row => prior.Find(row.View).Exists(row.Sample.SamePresentation))) return retained.Map(static row => row.Sample).ToSeq();
                HashMap<uint, CameraSample> dropped = prior.Filter(removed);
                if (retained.IsSome || !dropped.IsEmpty)
                    _ = Samples.Swap(held => retained.Match(row => held.AddOrUpdate(row.View, row.Sample), () => held.RemoveRange(dropped.Keys)));
                return toSeq(dropped.Values);
            })
            from released in IO.lift(() => Calls.Disposed(retired))
            select unit).Uninterrupted;

    // --- [LOADING]

    private IO<Resident> Begin(SlotKey key, Seq<CameraPicture> batch, Request request)
        => (from resident in Scopes.Owned(IO.env.Bind(environment =>
                Scopes.Acquired(IO.lift(() => new Resident(request, environment.Resources)), static held => held.DisposeFrames)))
            from attempt in Scopes.Owned(unitIO)
            let page = new Page(resident, attempt)
            from prior in _pages.Exchange(held => held.AddOrUpdate(key, page))
            let previous = prior.Find(key)
            let source = (previous.ToSeq() + prior.Find(key with { Complete = false }).ToSeq()).Map(static held => held.Resident.Value)
                .Find(held => held.Request.Device == request.Device)
            from carried in Carry(resident.Value, source, key.Complete ? [] : request.Content).Ensuring(Retire(previous.ToSeq()))
            from loading in key.Complete
                ? (ReadDepth(resident.Value) >> Pending(batch, resident.Value).IterM(picture => Load(picture, resident.Value, unitIO)))
                    .Ensuring(MainLoop.Post(Current(key, page, Trimmed(held => held == key))))
                : Scopes.Forked(Loading(key, batch, page) | @catch(RhinoResults.NotCancelled,
                    static error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))))).Scoped(Some(attempt.Scope)).Map(unit)
            select resident.Value).Scoped(Some(scope));

    private IO<Unit> Current(SlotKey key, Page page, IO<Unit> work)
        => IO.lift(() => _pages.Value.Find(key).Exists(held => ReferenceEquals(held, page))).Bind(current => when(current, work).As());

    private IO<Unit> Loading(SlotKey key, Seq<CameraPicture> batch, Page page) {
        Resident resident = page.Resident.Value;
        IO<Unit> redraw = IO.lift(() => Viewports.Served(document, key.View)).Bind(current => current.Map(view =>
            key.Slot.Projection.Flat ? IO.lift(() => view.RedrawOverlays()).Map(unit) : IO.lift(view.Redraw)).IfNone(unitIO));
        IO<Unit> publish = Current(key, page, redraw);
        return (resident.Request.Depth.Map(_ => ReadDepth(resident) >> MainLoop.Post(publish)).ToSeq()
            + Pending(batch, resident).Map(picture => Load(picture, resident, progressed(key, publish))))
            .MapM(static work => Scopes.Forked(work))
            .Bind(static forks => forks.IterM(static fork => fork.Await))
            .Bind(_ => MainLoop.Post(Current(key, page, resident.Changed(frames => !resident.Request.Slot.Grouped || frames.Values.All(static frame => frame.Exact.IsSome)
                ? frames.Map(static frame => frame with { Fallback = None }) : frames)
                >> redraw)));
    }

    private static IO<Unit> ReadDepth(Resident resident)
        => resident.Request.Depth.Filter(_ => resident.Depth.Value.IsNone).Map(read =>
            (read.Transferring(offered => IO.lift(Fault.Unless(offered.ForAll(scene => scene.ReadableOn(resident.Request.Device)),
                RhinoReason.Unsupported, resident.Request.Device)) >> resident.Depth.Exchange(_ => offered).Map(unit),
                static offered => IO.lift(() => Calls.Disposed(offered.ToSeq())))
             | @catch(RhinoResults.NotCancelled, static error => IO.lift(() => Session.Failed(error, nameof(CameraPicture)))))
            .Scoped(resident.Resources)).IfNone(unitIO);

    private static IO<Unit> Carry(Resident resident, Option<Resident> prior, HashSet<CameraPicture.FrameKey> visible)
        => prior.Map(held =>
            (from offered in IO.lift(() => held.Reused(resident.Request, visible))
             from frames in resident.Changed(_ => offered)
             from depth in IO.lift(() => held.Depth.Value.Bind(static scene => scene.Retain()))
             from stored in resident.Depth.Exchange(_ => depth)
             select unit).Uninterrupted).IfNone(unitIO);

    private static Seq<CameraPicture> Pending(Seq<CameraPicture> batch, Resident resident)
        => toSeq(batch.DistinctBy(static picture => picture.Frame)).Filter(picture => !resident.Frames.Value[picture.Frame].Result.IsSome).Strict();

    private static IO<Unit> Load(CameraPicture picture, Resident resident, IO<Unit> progress) {
        IO<Unit> Store(Fin<CameraFrame> result)
            => resident.Changed(frames => frames.AddOrUpdate(picture.Frame, frames[picture.Frame] with { Result = Some(result) }));
        Request request = resident.Request;
        return (IO.lift(() => picture.Render(request.Size)).Flatten().Transferring(
                frame => IO.lift(Fault.Unless(frame.ReadableOn(request.Device), RhinoReason.Unsupported, (picture.Frame, request.Device))) >> Store(frame),
                static frame => IO.lift(frame.Dispose)).Scoped(resident.Resources).RetryWhile(picture.Retry, RhinoResults.NotCancelled)
            | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, nameof(CameraPicture))) >> Store(error))) >> progress;
    }
}
