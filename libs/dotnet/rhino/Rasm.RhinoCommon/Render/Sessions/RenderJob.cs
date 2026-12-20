using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Microsoft.VisualStudio.Threading;
using Rasm.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Engines;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RegionOutput {
    Window = (int)rhino_render_region_output.window,
    Viewport = (int)rhino_render_region_output.viewport,
    Enlarged = (int)rhino_render_region_output.enlarged,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record Renderer {
    public sealed record Current : Renderer;

    public sealed record Installed(Guid PlugIn) : Renderer;

    public sealed record Own(RenderEngine Engine) : Renderer;

    public static Preference<Guid> Chosen { get; } = Preference.Of(
        IO.lift(static () => Utilities.DefaultRenderPlugInId),
        static id => Calls.Accepted(() => Utilities.SetDefaultRenderPlugIn(id)),
        Some(HostEvent.Of<EventHandler, EventArgs>(static handler => RhinoApp.RendererChanged += handler, static handler => RhinoApp.RendererChanged -= handler,
            static deliver => (_, args) => deliver(args)).Signal()));

    public IO<Guid> Id
        => this switch {
            Current => Chosen.Read,
            Installed { PlugIn: var plugIn } => IO.pure(plugIn),
            Own => IO.lift(static () => Session.Product),
        };
}

public closed record RenderStart {
    public sealed record Full : RenderStart;

    public sealed record Region(ViewportTarget Viewport, RenderRegion Area, RegionOutput Output = RegionOutput.Window) : RenderStart {
        public IO<T> Framed<T>(RhinoDoc doc, Func<ViewportRef, Fin<Rectangle>, IO<T>> body)
            => RenderSettingsSource.Read(doc, settings => Framed(doc, settings, body));

        internal IO<T> Framed<T>(RhinoDoc doc, RenderSettings settings, Func<ViewportRef, Fin<Rectangle>, IO<T>> body)
            => Viewports.With(doc, Viewport, port => use(() => settings.SafeFrame).Map(frame => Area.Of(port.Viewport.Size, frame))
                .Bracket().Bind(area => body(port, area)));
    }
}

public sealed record MaterialOverride(Action<Material> Shade, Guid Provider) {
    public bool Linear { get; init; }

    public static MaterialOverride Clay(Guid provider, float albedo = 0.8f, float roughness = 0.5f)
        => new(material => {
            material.ToPhysicallyBased();
            (material.PhysicallyBased.BaseColor, material.PhysicallyBased.Roughness) = (new Color4f(albedo, albedo, albedo, 1f), roughness);
        }, provider) { Linear = true };

    public IO<T> Within<T>(RhinoDoc doc, IO<T> body)
        => (from gamma in iff(Linear, Lights.PreProcessGamma(doc), IO.pure(1f)).As()
            from encoded in use(static () => new Material())
            from shaded in IO.lift(() => Shade(encoded))
            from colored in IO.lift(() => encoded.IsPhysicallyBased switch {
                true => ignore(encoded.PhysicallyBased.BaseColor = Color4f.ApplyGamma(encoded.PhysicallyBased.BaseColor, 1f / gamma)),
                false => ignore(encoded.DiffuseColor = Color4f.ApplyGamma(new Color4f(encoded.DiffuseColor), 1f / gamma).AsSystemColor()),
            })
            from render in use(() => RenderMaterial.FromMaterial(encoded, doc))
            let inputs = ContentKeys.Of(nameof(MaterialOverride), stream => stream.Integer(render.RenderHash))
            from registered in new MeshProvider(
                    nameof(MaterialOverride),
                    Provider,
                    (request, document, _) => IO.pure((Provides: request.Display.IsNone && document.RuntimeSerialNumber == doc.RuntimeSerialNumber, request.Flags)),
                    (request, _, _, _, previous) => IO.lift(() => previous.Iter(instance => (instance.Material, instance.IsForcedMaterial) = (render, true)))
                        .Map(_ => new MeshBuild(previous, inputs, request.Flags)))
                .Register
            from ready in MeshRequest.Ready(doc, [])
            from value in body
            select value).Bracket();
}

public sealed record JobSnapshot(RhinoDoc Document, RenderJob Job, Option<RenderSession> Session, Option<RenderSessionState> State);

public sealed unsafe record RenderJob {

    // --- [STATE]

    private static readonly Atom<HashMap<uint, Invocation>> s_running = Atom(HashMap<uint, Invocation>());

    private readonly Option<bool> _closes;

    public Renderer Renderer { get; init; } = new Renderer.Current();

    public RenderStart Start { get; init; } = new RenderStart.Full();

    public RunMode Mode { get; init; } = RunMode.Scripted;

    public bool Preview { get; init; }

    public Option<RenderView> View { get; init; }

    public Option<CameraView> Camera { get; init; }

    public Option<RenderSize> Size { get; init; }

    [Range(0d, 1d)] public double Overscan { get; init; }

    public Seq<Step<RenderSettings>> Settings { get; init; }

    public bool Closes {
        get => _closes.IfNone(Renderer is Renderer.Own && Start is not RenderStart.Region { Output: RegionOutput.Viewport });
        init => _closes = Some(value);
    }

    public Option<NodaTime.Duration> Time { get; init; }

    public Option<CameraView> PreviousCamera { get; init; }

    public Option<MaterialOverride> Material { get; init; }

    internal Seq<Step<RenderSettings>> Steps => [.. View.Map(static view => view.Chosen).ToSeq(), .. Size.Map(static size => size.Chosen).ToSeq(), .. Settings];

    public RenderJob ForMoment(RenderMoment moment, Option<CameraView> previous = default)
        => this with {
            Camera = moment.Camera || Camera,
            Settings = Settings + moment.Settings,
            Time = moment.Time || Time,
            PreviousCamera = previous || PreviousCamera,
        };

    public IO<T> Take<T>(RhinoDoc doc, RenderMoment moment, Option<CameraView> previous, Func<TakeFrame, IO<T>> work) {
        RenderJob job = ForMoment(moment, previous);
        return job.Run(doc, session => TakeFrame.Read(doc, job, moment, session).Bind(work));
    }

    internal IO<T> Inspect<T>(RhinoDoc doc, Func<RenderSettings, IO<T>> read)
        => use(RenderSettingsSource.Snapshot(doc)).Bind(settings => EditStage.InPlace<RenderSettings>().Apply(settings, Steps))
            .Bind(read).Bracket();

    public static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_running).Signal();

    public static Option<RenderJob> Running(RhinoDoc doc) => s_running.Value.Find(doc.RuntimeSerialNumber).Map(static held => held.Job);

    public static IO<Option<RenderSession>> Current(RhinoDoc doc)
        => IO.lift(() => s_running.Value.Find(doc.RuntimeSerialNumber))
            .Bind(found => found.Traverse(static held => held.Current).As())
            .Map(static found => found.Flatten());

    internal static IO<Option<(RenderJob Job, RenderSession Session)>> Observed(RhinoDoc doc, RenderSession session)
        => from active in IO.lift(() => s_running.Value.Find(doc.RuntimeSerialNumber)
               .Bind(invocation => invocation.Open.Map(open => (invocation.Job, open.Session, open.Watch))))
           from found in active.Traverse(open => open.Watch.Current(open.Session)
               .Map(id => Conversions.Present(id == session.Id, id).Map(_ => (open.Job, Session: open.Watch.Framed(session))))).As()
           select found.Flatten();

    // --- [RUNS]

    public static IO<Seq<JobSnapshot>> Jobs
        => from running in s_running.ValueIO
           from rows in toSeq(running.AsIterable()).MapM(static row =>
               from session in row.Value.Current
               from state in session.Traverse(static held => held.State).As()
                   | @catch(static error => error.Only(RhinoReason.Declined, RhinoReason.Missing), static _ => IO.pure(Option<RenderSessionState>.None))
               select Optional(RhinoDoc.FromRuntimeSerialNumber(row.Key)).Map(document => new JobSnapshot(document, row.Value.Job, session, state)))
           select rows.Somes().Strict();

    public static IO<Option<RenderSessionState>> Control(RhinoDoc doc, SessionControl control)
        => from active in IO.lift(() => s_running.Value.Find(doc.RuntimeSerialNumber).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)))
           from session in active.Current
           from state in session.Match(
               Some: held => held.Control(control),
               None: () => control switch {
                   SessionControl.Stop or SessionControl.Close => IO.liftAsync(() => active.Scope.CancelAsync().ToUnit()).Map(static _ => Option<RenderSessionState>.None)
                       | @catch(static error => error.HasException<ObjectDisposedException>(), static _ => IO.pure(Option<RenderSessionState>.None)),
                   SessionControl.Pause or SessionControl.Resume => IO.fail<Option<RenderSessionState>>(Fault.Of(RhinoReason.Unavailable, (doc.RuntimeSerialNumber, control))),
               })
           select state;

    public IO<T> Run<T>(RhinoDoc doc, Func<RenderSession, IO<T>> finished)
        => IO.env.Bind(parent => Scopes.Transfer(() => EnvIO.New(token: parent.Token), scope =>
            Scopes.Acquired(
                    Calls.Of(() => new Invocation(this, scope.Source)).Bind(active => s_running.SwapIO(jobs => jobs.TryAdd(doc.RuntimeSerialNumber, active))
                        .Bind(jobs => IO.lift(jobs.Find(doc.RuntimeSerialNumber).Filter(held => held.Ticket == active.Ticket)
                            .ToFin(Fault.Of(RhinoReason.Taken, doc.RuntimeSerialNumber))))),
                    active => s_running.SwapIO(jobs => jobs.Find(doc.RuntimeSerialNumber).Exists(held => held.Ticket == active.Ticket)
                        ? jobs.Remove(doc.RuntimeSerialNumber) : jobs).Map(unit))
                .Bind(invocation => RenderSettingsSource.Within(doc, Steps, Prepared(doc, invocation, finished)))
                .Bracket()
                .Scoped(Some(scope))));

    private IO<T> Prepared<T>(RhinoDoc doc, Invocation invocation, Func<RenderSession, IO<T>> finished)
        => IO.lift(Fault.Unless(Overscan is >= 0d and <= 1d && (Overscan is 0d || Start is RenderStart.Full), RhinoReason.OutOfRange, (Start, Overscan)))
            .Bind(_ => Camera.IsNone && Overscan is 0d
                ? Rendered(doc, invocation, None, None, finished)
                : Placed(doc, invocation, finished));

    private IO<T> Placed<T>(RhinoDoc doc, Invocation invocation, Func<RenderSession, IO<T>> finished)
        => from view in RenderSettingsSource.Read(doc, static settings => IO.lift(RenderView.Of(settings)))
           from supported in IO.lift(Fault.Unless(Start is RenderStart.Region || view is not RenderView.Snapshot,
               RhinoReason.Unsupported, (view, Camera, Overscan)))
           let target = Start is RenderStart.Region region ? region.Viewport : view.Target
           from opening in Camera.Match(Some: camera => IO.lift(() => camera.In(doc.ModelUnits)).OnMainThread,
               None: () => new CameraSource.Rendered().Read(doc))
           from extent in Overscan > 0d ? RenderFraming.Extent.Read(doc) : IO.pure(opening.Pixels)
           from padded in IO.lift(Overscan > 0d
               ? opening.Sized(extent).Bind(camera => camera.Overscanned(Overscan)).Map(static held => (held.Padded, Window: Some(held.DataWindow)))
               : (Padded: opening, Window: Option<Rectangle>.None))
           let steps = Start is RenderStart.Full && view is RenderView.Named ? Seq(new RenderView.Active().Chosen) : []
           from value in RenderSettingsSource.Within(doc,
               padded.Window.IsSome ? steps.Add(new RenderSize.Fixed(padded.Padded.Pixels).Chosen) : steps,
               padded.Padded.Within(doc, target, Rendered(doc, invocation, Some(padded.Padded), padded.Window, finished)))
           select value;

    private IO<T> Rendered<T>(RhinoDoc doc, Invocation invocation, Option<CameraView> camera, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => Material.Fold(Watched(doc, invocation, camera, window, finished), (body, material) => material.Within(doc, body));

    private IO<T> Watched<T>(RhinoDoc doc, Invocation invocation, Option<CameraView> camera, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => (from source in Start switch {
            RenderStart.Full => IO.pure((Camera: camera, Region: Option<EnginePipeline.Region>.None)),
            RenderStart.Region region => region.Framed(doc, (port, area) =>
                from rectangle in IO.lift(area)
                let framed = new EnginePipeline.Region(port, rectangle, region.Output)
                from opening in camera.Match(Some: IO.pure, None: () => new CameraSource.Port(region.Viewport).Read(doc))
                from source in IO.lift((opening.Pixels == framed.ViewportSize ? opening : opening.Sized(framed.ViewportSize))
                    .Bind(view => view.Cropped(rectangle)))
                select (Camera: Some(source), Region: Some(framed))),
        }
            let watch = new RenderObservations(session => session with {
                SourceCamera = source.Camera,
                SourceRegion = source.Region.Map(static region => (Viewport: region.ViewportSize, Crop: region.Area)),
                DataWindow = window.IfNone(session.DataWindow),
                Overscan = Overscan,
            })
            from ends in RenderingEvent.Events.Of<RenderingEvent.Finished>().WithHeadless().In(doc).Within(watch.Finished)
            from clones in RenderingEvent.Events.Of<RenderingEvent.Cloned>().WithHeadless().Within(watch.Cloned)
            from closing in DocumentEvents.Closing.WithHeadless().In(doc).Signal().Within(_ => watch.Closed)
            from value in Started(doc, source.Camera, source.Region, started =>
                (s_running.SwapIO(jobs => jobs.AddOrUpdate(doc.RuntimeSerialNumber, invocation with { Open = Some((started, watch)) }))
                    >> Finished(watch, started).Bind(session => Completed(session, finished)))
                .Ensuring(when(Closes, watch.Read(started).Bind(static held => held.Traverse(static session => session.Close).As().Map(unit))).As()))
            select value).Bracket();

    private sealed record Invocation(RenderJob Job, CancellationTokenSource Scope) {
        internal Guid Ticket { get; } = Guid.NewGuid();
        internal Option<(Guid Session, RenderObservations Watch)> Open { get; init; }
        internal IO<Option<RenderSession>> Current => Open.Match(Some: static run => run.Watch.Read(run.Session), None: static () => IO.pure(Option<RenderSession>.None));
    }

    private static IO<RenderSession> Finished(RenderObservations watch, Guid started)
        => IO.env.Bind(scope => (watch.Follow(started).Scoped(Some(scope))
            | @catch(static error => error.Is(Errors.Cancelled), _ => Stopped(watch, started))).Uninterrupted);

    private static IO<T> Completed<T>(RenderSession session, Func<RenderSession, IO<T>> finished)
        => from state in session.State
           from live in IO.lift(Fin<Unit> () => state switch { { Canceled: true } or { Status: RenderStatus.Canceled } => Errors.Cancelled,
               { Status: RenderStatus.Completed } => unit,
               _ => Fault.Of(RhinoReason.Unfinished, (session.Id, state.Status)),
           })
           from size in session.Frame.Size
           from framed in IO.lift(Fault.Unless(RenderRegion.Fits(session.DataWindow, size)
               && (session.Overscan is 0d || session.SourceCamera.ForAll(camera => camera.Pixels == size)),
               RhinoReason.Mismatched, (size, session.DataWindow, session.Id)))
           from result in finished(session)
           select result;

    private sealed class RenderObservations(Func<RenderSession, RenderSession> frame) {
        private readonly Atom<(HashMap<Guid, bool> Ended, HashMap<Guid, Guid> Moved, bool Closed)> _changes = Atom((HashMap<Guid, bool>(), HashMap<Guid, Guid>(), false));
        private readonly AsyncAutoResetEvent _turns = new();

        private IO<Unit> Changed => IO.lift(_turns.Set);

        internal IO<Unit> Finished(RenderingEvent.Finished ended)
            => _changes.SwapIO(held => (held.Ended.AddOrUpdate(ended.Session, ended.Succeeded), held.Moved, held.Closed)).Bind(_ => Changed);

        internal IO<Unit> Cloned(RenderingEvent.Cloned cloned) => _changes.SwapIO(held =>
            cloned.From == cloned.To || Traced(held.Moved, cloned.To) == cloned.From
                ? held : (held.Ended, held.Moved.AddOrUpdate(cloned.From, cloned.To), held.Closed)).Bind(_ => Changed);

        internal IO<Unit> Closed => _changes.SwapIO(held => (held.Ended, held.Moved, true)).Bind(_ => Changed);

        internal IO<Guid> Current(Guid session) => _changes.ValueIO.Map(held => Traced(held.Moved, session));

        internal RenderSession Framed(RenderSession session) => frame(session);

        internal IO<Option<RenderSession>> Read(Guid session)
            => Current(session).Bind(RenderSession.Find).Map(found => found.Map(Framed));

        internal IO<RenderSession> Follow(Guid session)
            => (from held in _changes.ValueIO
                let id = Traced(held.Moved, session)
                from live in IO.lift(Fault.Unless(!held.Closed, RhinoReason.Unavailable, id))
                from found in RenderSession.Find(id)
                from done in found.Match(
                    Some: current => Observed(session, current),
                    None: () => Moved(session, id, Fault.Of(RhinoReason.Unavailable, id)))
                select done).RepeatUntil(static found => found.IsSome)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, session))));

        private IO<Option<RenderSession>> Observed(Guid original, RenderSession current)
            => (from watching in current.Events.Of<RenderWindowEvent.SessionStateChanged>().WithHeadless().Within(_ => Changed)
                from state in current.State
                from held in _changes.ValueIO
                from live in IO.lift(Fault.Unless(!held.Closed, RhinoReason.Unavailable, current.Id))
                from done in Traced(held.Moved, original) != current.Id ? IO.pure(Option<RenderSession>.None) :
                    (state.Canceled || state.Status is RenderStatus.Canceled, held.Ended.Find(current.Id).Exists(static succeeded => !succeeded), state.Status) switch {
                        (true, _, _) => IO.pure(Some(frame(current))),
                        (_, true, _) => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unfinished, (current.Id, state.Status))),
                        (_, _, var status) when status.Live =>
                            Session.Waited(token => _turns.WaitAsync(token).ToUnit()).Map(static _ => Option<RenderSession>.None),
                        _ => IO.pure(Some(frame(current))),
                    }
                select done).Bracket()
                .Catch(error => error.Only(RhinoReason.Missing, RhinoReason.Unavailable) ? Moved(original, current.Id, error) : IO.fail<Option<RenderSession>>(error)).As();

        private IO<Option<RenderSession>> Moved(Guid original, Guid stale, Error error)
            => Current(original).Bind(active => active == stale ? IO.fail<Option<RenderSession>>(error) : IO.pure(Option<RenderSession>.None));

        private static Guid Traced(HashMap<Guid, Guid> moved, Guid session)
            => moved.Find(session).Match(Some: next => Traced(moved, next), None: () => session);
    }

    private static IO<RenderSession> Stopped(RenderObservations watch, Guid session)
        => (from active in watch.Current(session)
            from found in RenderSession.Find(active)
            from stopped in found.Traverse(static held => held.Stop).As()
            select unit) >> IO.fail<RenderSession>(Errors.Cancelled);

    // --- [STARTS]

    private IO<T> Started<T>(RhinoDoc doc, Option<CameraView> camera, Option<EnginePipeline.Region> region, Func<Guid, IO<T>> finished)
        => Renderer switch {
            Renderer.Own { Engine: var engine } => EnginePipeline.Run(doc, engine, Start, Mode, Preview, region, finished, camera),
            Renderer.Current => Launched(doc, Guid.Empty, region).Bind(finished),
            Renderer.Installed { PlugIn: var plugIn } => Launched(doc, plugIn, region).Bind(finished),
        };

    private IO<Guid> Launched(RhinoDoc doc, Guid renderer, Option<EnginePipeline.Region> region)
        => from request in IO.lift(() => region.Match(
               Some: frame => Request(renderer, frame.Port.View.RuntimeSerialNumber, frame.Area, frame.Output),
               None: () => Request(renderer, 0u, Rectangle.Empty, RegionOutput.Window))).OnMainThread
           from launch in IO.lift(() => Native.Value<rhino_render_launch>(doc.RuntimeSerialNumber, result => Called(doc.RuntimeSerialNumber, request, result))).OnMainThread
           from accepted in IO.lift(((Result)launch.command_result).ToFin(Renderer))
           from session in IO.lift(Conversions.Present(launch.session).ToFin(Fault.Of(RhinoReason.Declined, Renderer)))
           select session;

    private rhino_render_request Request(Guid renderer, uint view, Rectangle area, RegionOutput output)
        => new() { renderer = renderer, area = area, view = view, output = (rhino_render_region_output)output, preview = Preview, scripted = Mode is RunMode.Scripted };

    private static rhino_status Called(uint document, rhino_render_request request, rhino_render_launch* result) => HostNative.rhino_render_start(document, &request, result);
}
