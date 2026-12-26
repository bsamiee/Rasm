using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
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
            => Framed(doc, doc, (port, crop) => body(port, crop.Map(static held => held.Area)));

        internal IO<T> Framed<T>(RhinoDoc doc, RenderSettingsSource source, Func<ViewportRef, Fin<RenderCrop>, IO<T>> body)
            => Viewports.With(doc, Viewport, port => RenderSettingsSource.Read(source, settings =>
                use(() => settings.SafeFrame).Map(frame => {
                    Size size = port.Viewport.Size;
                    int width = settings.UseViewportSize ? size.Width : settings.ImageSize.Width;
                    return Area.Of(size, frame).Bind(area => {
                        double height = double.Round(width * (double)area.Height / area.Width, MidpointRounding.ToEven);
                        return Fault.Unless(Output is not RegionOutput.Enlarged || (width > 0 && height <= int.MaxValue), RhinoReason.OutOfRange, (width, height))
                            .Map(_ => new RenderCrop(port.View, size, area, Output, Output is RegionOutput.Enlarged ? new Size(width, int.Max(1, (int)height)) : area.Size));
                    });
                }).Bracket()).Bind(crop => body(port, crop))).OnMainThread;
    }

    internal IO<T> Within<T>(RhinoDoc doc, Option<CameraView> camera, Func<RenderSource, IO<T>> render)
        => this switch {
            Full => render(new RenderSource(doc, this, camera, None)),
            Region region => region.Framed(doc, doc, (port, area) =>
                from crop in IO.lift(area)
                from opening in camera.Match(Some: IO.pure, None: () => CameraSource.Read(doc, port))
                from framed in IO.lift(opening.Sized(crop.Viewport).Bind(view => view.Cropped(crop.Area)))
                from result in render(new RenderSource(doc, this, Some(framed), Some(crop)))
                select result),
        };
}

internal sealed record RenderCrop(RhinoView View, Size Viewport, Rectangle Area, RegionOutput Output, Size Extent);

internal sealed record RenderSource(RhinoDoc Document, RenderStart Start, Option<CameraView> Camera, Option<RenderCrop> Crop) {
    internal IO<T> WithCamera<T>(Func<CameraView, IO<T>> body)
        => Camera.Match(
            Some: body,
            None: () => IO.env.Bind(scope =>
                (from source in use(() => new RenderSourceView(Document))
                 from view in use(Calls.Of(source.GetViewInfo))
                 from camera in IO.lift(() => CameraSource.Viewed(view, Document))
                 from value in body(camera).Scoped(Some(scope))
                 select value).Bracket().OnMainThread));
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
            from prepared in Contents.Ready(doc, Some(render))
            let inputs = ContentKeys.Of(nameof(MaterialOverride), stream => stream.Integer(render.RenderHash))
            from registered in new MeshProvider(
                    nameof(MaterialOverride),
                    Provider,
                    (request, document, _) => IO.pure(Conversions.Present(request.Display.IsNone && document.RuntimeSerialNumber == doc.RuntimeSerialNumber, inputs)),
                    (_, _, _, _, previous) => IO.pure(IO.lift(() => previous.Iter(instance => (instance.Material, instance.IsForcedMaterial) = (render, true))).Map(_ => previous)))
                .Register
            from ready in MeshRequest.Ready(doc, [])
            from value in body
            select value).Bracket();
}

public sealed record JobSnapshot(RhinoDoc Document, RenderJob Job, Option<RenderSession> Session, Option<RenderSessionState> State);

public sealed unsafe record RenderJob {
    private sealed record Invocation(RenderJob Job, CancellationTokenSource Scope) {
        internal Option<RenderWatch> Open { get; init; }
        internal IO<Option<RenderSession>> Current => Open.Map(static watch => watch.Read).IfNone(IO.pure(Option<RenderSession>.None));
    }

    private sealed record RenderWatch(Func<RenderSession, RenderSession> Frame) {
        private readonly Atom<(HashSet<Guid> Failed, HashMap<Guid, Guid> Clones, bool Closed)> _changes = Atom((HashSet<Guid>(), HashMap<Guid, Guid>(), false));
        private readonly AsyncAutoResetEvent _turns = new();

        internal Guid Started { get; init; }

        internal IO<Unit> Listen(RhinoDoc doc)
            => from ends in RenderingEvent.Events.Of<RenderingEvent.Finished>().WithHeadless().In(doc).Within(ended =>
                   _changes.SwapIO(held => (ended.Succeeded ? held.Failed.Remove(ended.Session) : held.Failed.TryAdd(ended.Session), held.Clones, held.Closed)).Bind(_ => Changed))
               from clones in RenderingEvent.Events.Of<RenderingEvent.Cloned>().WithHeadless().Within(clone =>
                   _changes.SwapIO(held => Traced(held.Clones, clone.To) == clone.From ? held : (held.Failed, held.Clones.AddOrUpdate(clone.From, clone.To), held.Closed)).Bind(_ => Changed))
               from closing in DocumentEvents.Closing.WithHeadless().In(doc).Signal().Within(_ => _changes.SwapIO(held => (held.Failed, held.Clones, true)).Bind(_ => Changed))
               select unit;

        private IO<Unit> Changed => IO.lift(_turns.Set);

        internal Guid Id => Traced(_changes.Value.Clones, Started);

        private static Guid Traced(HashMap<Guid, Guid> clones, Guid session) {
            while (clones.TryGetValue(session, out Guid next))
                session = next;
            return session;
        }

        internal IO<Option<RenderSession>> Read
            => IO.lift(() => Id).Bind(RenderSession.Find).Map(found => found.Map(Frame));

        internal IO<Unit> Release(bool stop, bool close)
            => when(stop || close, Read.Bind(found => found.Traverse(held =>
                when(stop, held.Stop).As().Ensuring(when(close, held.Close))).As().Map(unit))).As();

        internal IO<RenderSession> Follow
            => (from id in IO.lift(() => Id)
                from found in RenderSession.Find(id)
                from done in found.Match(
                        Some: current => Observe(current),
                        None: () => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unavailable, id)))
                    .Catch(error => error.Only(RhinoReason.Missing, RhinoReason.Unavailable) && Id != id
                        ? IO.pure(Option<RenderSession>.None) : IO.fail<Option<RenderSession>>(error)).As()
                select done).RepeatUntil(static found => found.IsSome)
                .Bind(found => IO.lift(Conversions.Required(found, subject: Started)));

        private IO<Option<RenderSession>> Observe(RenderSession current)
            => current.Events.Of<RenderWindowEvent.SessionStateChanged>().WithHeadless().Within(_ => Changed)
                .Bind(_ => (from state in current.State
                            from held in _changes.ValueIO
                            from done in state.Status switch {
                                _ when held.Closed => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unavailable, current.Id)),
                                _ when Traced(held.Clones, Started) != current.Id => IO.pure(Option<RenderSession>.None),
                                _ when state.Canceled || state.Status is RenderStatus.Canceled => IO.fail<Option<RenderSession>>(Errors.Cancelled),
                                RenderStatus.Completed when !held.Failed.Contains(current.Id) => Completed(Frame(current)).Map(Some),
                                var status when status.Live && !held.Failed.Contains(current.Id) =>
                                    Session.Waited(token => _turns.WaitAsync(token).ToUnit()).Map(static _ => Option<RenderSession>.None),
                                _ => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unfinished, (current.Id, state.Status))),
                            }
                            select done).RepeatUntil(done => done.IsSome || Id != current.Id)).Bracket();

        private static IO<RenderSession> Completed(RenderSession session)
            => session.Frame.Size.Bind(size => IO.lift(Fault.Unless(RenderRegion.Fits(session.DataWindow, size)
                    && (session.Overscan is 0d || session.SourceCamera.ForAll(camera => camera.Pixels == size)),
                    RhinoReason.Mismatched, (size, session.DataWindow, session.Id))
                .Map(_ => session)));
    }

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

    // --- [FRAMING]

    public IO<Size> Extent(RhinoDoc doc) => Inspect(doc, static (pixels, _) => IO.pure(pixels));

    private Fin<Unit> Framing => Fault.Unless(Overscan is >= 0d and <= 1d && (Overscan is 0d || Start is RenderStart.Full), RhinoReason.OutOfRange, (Start, Overscan));

    private Fin<RenderView> Selected(RenderSettings settings)
        => RenderView.Of(settings).Bind(view => Fault.Unless(Start is RenderStart.Region || (Camera.IsNone && Overscan is 0d) || view is not RenderView.Snapshot,
            RhinoReason.Unsupported, (view, Camera, Overscan)).Map(_ => view));

    private IO<(CameraView Camera, Option<Rectangle> Window)> Framed(RhinoDoc doc, RenderView view, IO<Size> extent)
        => Camera.Match(Some: camera => IO.lift(() => camera.In(doc.ModelUnits)).OnMainThread, None: () => new CameraSource.Rendered(Some(view)).Read(doc))
            .Bind(opening => Overscan is 0d ? IO.pure((opening, Option<Rectangle>.None))
                : extent.Bind(size => IO.lift(opening.Sized(size).Bind(camera => camera.Overscanned(Overscan)).Map(static frame => (frame.Padded, Some(frame.DataWindow))))));

    internal IO<T> Inspect<T>(RhinoDoc doc, Func<Size, RenderSettings, IO<T>> read)
        => (from valid in IO.lift(Framing)
            from settings in use(RenderSettingsSource.Snapshot(doc))
            from edited in EditStage.InPlace<RenderSettings>().Apply(settings, Steps)
            from view in IO.lift(Selected(edited))
            from size in Start switch {
                RenderStart.Full => edited.UseViewportSize ? view.ViewportSize(doc) : IO.pure(edited.ImageSize),
                RenderStart.Region region => region.Framed(doc, new RenderSettingsSource.Detached(edited), static (_, area) => IO.lift(area.Map(static crop => crop.Extent))),
            }
            from extent in Overscan > 0d ? Framed(doc, view, IO.pure(size)).Map(static frame => frame.Camera.Pixels) : IO.pure(size)
            from result in read(extent, edited)
            select result).Bracket().OnMainThread;

    // --- [RUNS]

    public static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_running).Signal();

    public static Option<RenderJob> Running(RhinoDoc doc) => s_running.Value.Find(doc.RuntimeSerialNumber).Map(static held => held.Job);

    public static IO<Option<RenderSession>> Current(RhinoDoc doc)
        => IO.lift(() => s_running.Value.Find(doc.RuntimeSerialNumber)).Bind(found => found.Map(static run => run.Current).IfNone(IO.pure(Option<RenderSession>.None)));

    internal static IO<Option<(RenderJob Job, RenderSession Session)>> Observed(RhinoDoc doc, RenderSession session)
        => s_running.ValueIO.Map(jobs =>
            from active in jobs.Find(doc.RuntimeSerialNumber)
            from open in active.Open
            where open.Id == session.Id
            select (active.Job, open.Frame(session)));

    public static IO<Seq<JobSnapshot>> Jobs
        => s_running.ValueIO.Bind(static running => running.AsIterable().ChooseM(static row =>
            from session in row.Value.Current
            from state in session.Traverse(static held => held.State).As()
                | @catch(static error => error.Only(RhinoReason.Declined, RhinoReason.Missing), static _ => IO.pure(Option<RenderSessionState>.None))
            select Optional(RhinoDoc.FromRuntimeSerialNumber(row.Key)).Map(document => new JobSnapshot(document, row.Value.Job, session, state))));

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
        => (from valid in IO.lift(Framing)
            from parent in IO.env
            from scope in use(() => EnvIO.New(token: parent.Token))
            let serial = doc.RuntimeSerialNumber
            let invocation = new Invocation(this, scope.Source)
            from held in Scopes.Acquired(s_running.SwapIO(jobs => jobs.TryAdd(serial, invocation))
                    .Bind(jobs => IO.lift(jobs.Find(serial).Filter(active => ReferenceEquals(active, invocation)).ToFin(Fault.Of(RhinoReason.Taken, serial)))),
                _ => s_running.SwapIO(jobs => jobs.Remove(serial)).Map(unit))
            from result in RenderSettingsSource.Within(doc, Steps, (Camera.IsNone, Overscan) switch {
                (true, 0d) => Rendered(doc, held, None, None, finished),
                _ => Placed(doc, held, finished),
            }).Scoped(Some(scope))
            select result).Bracket();

    private IO<T> Placed<T>(RhinoDoc doc, Invocation invocation, Func<RenderSession, IO<T>> finished)
        => from view in RenderSettingsSource.Read(doc, settings => IO.lift(Selected(settings)))
           let target = Start is RenderStart.Region region ? region.Viewport : view.Target
           from frame in Framed(doc, view, RenderFraming.Extent.Read(doc))
           let steps = Start is RenderStart.Full && view is RenderView.Named ? Seq(new RenderView.Active().Chosen) : []
           from value in RenderSettingsSource.Within(doc,
               frame.Window.IsSome ? steps.Add(new RenderSize.Fixed(frame.Camera.Pixels).Chosen) : steps,
               frame.Camera.Within(doc, target, Rendered(doc, invocation, Some(frame.Camera), frame.Window, finished)))
           select value;

    private IO<T> Rendered<T>(RhinoDoc doc, Invocation invocation, Option<CameraView> camera, Option<Rectangle> window, Func<RenderSession, IO<T>> finished) {
        IO<T> start = Start.Within(doc, camera, source => (
            from scope in IO.env
            let watch = new RenderWatch(session => session with {
                SourceCamera = source.Camera,
                SourceRegion = source.Crop.Map(static crop => (crop.Viewport, crop.Area)),
                DataWindow = window.IfNone(session.DataWindow),
                Overscan = Overscan,
            })
            from events in watch.Listen(doc)
            from value in Started(source, started => {
                RenderWatch active = watch with { Started = started };
                return (s_running.SwapIO(jobs => jobs.SetItem(doc.RuntimeSerialNumber, invocation with { Open = Some(active) }))
                    >> active.Follow.Bind(finished).Scoped(Some(scope)))
                    .Ensuring(result => active.Release(result.IsFail && scope.Token.IsCancellationRequested, Closes));
            }).Uninterrupted
            select value).Bracket());
        return Material.Match(Some: material => material.Within(doc, start), None: () => Contents.Ready(doc) >> start);
    }

    private IO<T> Started<T>(RenderSource source, Func<Guid, IO<T>> finished)
        => Renderer is Renderer.Own own
            ? EnginePipeline.Run(source, own.Engine, Mode, Preview, finished)
            : IO.lift(() => {
                rhino_render_request request = new() {
                    renderer = Renderer is Renderer.Installed installed ? installed.PlugIn : Guid.Empty,
                    area = source.Crop.Map(static crop => crop.Area).IfNone(Rectangle.Empty),
                    view = source.Crop.Map(static crop => crop.View.RuntimeSerialNumber).IfNone(0u),
                    output = source.Crop.Map(static crop => (rhino_render_region_output)crop.Output).IfNone(rhino_render_region_output.window),
                    preview = Preview,
                    scripted = Mode is RunMode.Scripted,
                };
                uint serial = source.Document.RuntimeSerialNumber;
                return from launch in Native.Value<rhino_render_launch>(serial, result => Called(serial, request, result))
                       from accepted in ((Result)launch.command_result).ToFin(Renderer)
                       from session in Conversions.Present(launch.session).ToFin(Fault.Of(RhinoReason.Declined, Renderer))
                       select session;
            }).OnMainThread.Bind(finished);

    private static rhino_status Called(uint document, rhino_render_request request, rhino_render_launch* result) => HostNative.rhino_render_start(document, &request, result);
}
