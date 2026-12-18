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

        internal CameraView Framed(CameraView camera, Rectangle area)
            => Output is RegionOutput.Enlarged && camera.Pixels is { Width: > 0, Height: > 0 }
                ? camera with {
                    Window = camera.Window with {
                        Left = camera.Window.Left + (camera.Window.Right - camera.Window.Left) * area.Left / camera.Pixels.Width,
                        Right = camera.Window.Left + (camera.Window.Right - camera.Window.Left) * area.Right / camera.Pixels.Width,
                        Top = camera.Window.Top - (camera.Window.Top - camera.Window.Bottom) * area.Top / camera.Pixels.Height,
                        Bottom = camera.Window.Top - (camera.Window.Top - camera.Window.Bottom) * area.Bottom / camera.Pixels.Height,
                    },
                }
                : camera;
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

public sealed unsafe record RenderJob {

    // --- [STATE]

    private static readonly Atom<HashMap<uint, (RenderJob Job, Guid Session, RenderObservations Watch)>> s_running =
        Atom(HashMap<uint, (RenderJob Job, Guid Session, RenderObservations Watch)>());

    private readonly Option<bool> _closes;

    public Renderer Renderer { get; init; } = new Renderer.Current();

    public RenderStart Start { get; init; } = new RenderStart.Full();

    public RunMode Mode { get; init; } = RunMode.Scripted;

    public bool Preview { get; init; }

    public Option<RenderView> View { get; init; }

    public Option<RenderSize> Size { get; init; }

    [Range(0d, 1d)] public double Overscan { get; init; }

    public Seq<Step<RenderSettings>> Settings { get; init; }

    public bool Closes {
        get => _closes.IfNone(Renderer is Renderer.Own && Start is not RenderStart.Region { Output: RegionOutput.Viewport });
        init => _closes = Some(value);
    }

    public Option<NodaTime.Duration> Time { get; init; }

    public Option<MaterialOverride> Material { get; init; }

    internal Seq<Step<RenderSettings>> Steps => [.. View.Map(static view => view.Chosen).ToSeq(), .. Size.Map(static size => size.Chosen).ToSeq(), .. Settings];

    internal IO<T> Inspect<T>(RhinoDoc doc, Func<RenderSettings, IO<T>> read)
        => use(RenderSettingsSource.Snapshot(doc)).Bind(settings => EditStage.InPlace<RenderSettings>().Apply(settings, Steps))
            .Bind(read).Bracket();

    public static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_running).Signal();

    public static Option<RenderJob> Running(RhinoDoc doc) => s_running.Value.Find(doc.RuntimeSerialNumber).Map(static held => held.Job);

    public static IO<Option<RenderSession>> Current(RhinoDoc doc)
        => IO.lift(() => s_running.Value.Find(doc.RuntimeSerialNumber))
            .Bind(found => found.Traverse(static held => held.Watch.Read(held.Session)).As())
            .Map(static found => found.Flatten());

    // --- [RUNS]

    public IO<T> Run<T>(RhinoDoc doc, Func<RenderSession, IO<T>> finished)
        => RenderSettingsSource.Within(doc, Steps, Overscan switch {
            > 0d => Overscanned(doc, finished),
            _ => Rendered(doc, None, finished),
        });

    private IO<T> Overscanned<T>(RhinoDoc doc, Func<RenderSession, IO<T>> finished)
        => from valid in IO.lift(Fault.Unless(View.ForAll(static view => view is not RenderView.Snapshot), RhinoReason.Unsupported, (View, Overscan)))
           let view = View.IfNone(new RenderView.Active())
           from camera in new CameraSource.Rendered().Read(doc)
           from extent in RenderFraming.Extent.Read(doc)
           from padded in IO.lift(camera.Sized(extent).Bind(sized => sized.Overscanned(Overscan)))
           from value in RenderSettingsSource.Within(doc, [.. Activated(view), new RenderSize.Fixed(padded.Padded.Pixels).Chosen],
               padded.Padded.Within(doc, view.Target, Rendered(doc, Some(padded.DataWindow), finished)))
           select value;

    private static Seq<Step<RenderSettings>> Activated(RenderView view)
        => view switch {
            RenderView.Named => [new RenderView.Active().Chosen],
            RenderView.Active or RenderView.Specific or RenderView.Snapshot => [],
        };

    private IO<T> Rendered<T>(RhinoDoc doc, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => Material.Fold(Watched(doc, window, finished), (body, material) => material.Within(doc, body));

    private IO<T> Watched<T>(RhinoDoc doc, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => (from camera in Start switch {
            RenderStart.Full => new CameraSource.Rendered().Read(doc),
            RenderStart.Region region => region.Framed(doc, (_, area) =>
                from rectangle in IO.lift(area)
                from source in new CameraSource.Port(region.Viewport).Read(doc)
                select region.Framed(source, rectangle)),
        }
            let watch = new RenderObservations(camera)
            from ends in RenderingEvent.Events.Of<RenderingEvent.Finished>().Within(watch.Finished)
            from clones in RenderingEvent.Events.Of<RenderingEvent.Cloned>().Within(watch.Cloned)
            let document = doc.RuntimeSerialNumber
            from value in Started<T>(doc, started =>
                (from tracked in s_running.SwapIO(jobs => jobs.AddOrUpdate(document, (this, started, watch)))
                 from session in Finished(watch, started)
                 from result in Completed(session, window, finished).Ensuring(when(Closes, session.Close).As())
                 select result).Ensuring(s_running.SwapIO(jobs => jobs.Find(document).Exists(held => held.Session == started)
                     ? jobs.Remove(document) : jobs).Map(unit)))
            select value).Bracket();

    private IO<RenderSession> Finished(RenderObservations watch, Guid started)
        => from ended in IO.env.Bind(scope => (watch.Follow(started).Scoped(Some(scope))
               | @catch(static error => error.Is(Errors.Cancelled), _ => Stopped(watch, started))).Uninterrupted)
           from held in watch.Read(ended)
           from session in IO.lift(held.ToFin(Fault.Of(RhinoReason.Missing, ended)))
           select session;

    private static IO<T> Completed<T>(RenderSession session, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => from state in session.State
           from live in IO.lift(Fin<Unit> () => state switch { { Canceled: true } or { Status: RenderStatus.Canceled } => Errors.Cancelled,
               { Status: RenderStatus.Failed or RenderStatus.Aborted } => Fault.Of(RhinoReason.Unfinished, (session.Id, state.Status)),
               _ => unit,
           })
           from result in finished(window.Match(Some: held => session with { DataWindow = held }, None: () => session))
           select result;

    private sealed class RenderObservations(CameraView camera) {
        private readonly Atom<(HashSet<Guid> Ended, HashMap<Guid, Guid> Moved)> _changes = Atom((HashSet<Guid>(), HashMap<Guid, Guid>()));
        private readonly AsyncAutoResetEvent _turns = new();

        internal IO<Unit> Finished(RenderingEvent.Finished ended) => _changes.SwapIO(held => (held.Ended.TryAdd(ended.Session), held.Moved)).Bind(_ => IO.lift(_turns.Set));

        internal IO<Unit> Cloned(RenderingEvent.Cloned cloned) => _changes.SwapIO(held => (held.Ended, held.Moved.AddOrUpdate(cloned.From, cloned.To))).Bind(_ => IO.lift(_turns.Set));

        internal IO<Guid> Current(Guid session) => _changes.ValueIO.Map(held => Traced(held.Moved, session));

        internal IO<Option<RenderSession>> Read(Guid session)
            => Current(session).Bind(RenderSession.Find).Map(found => found.Map(render => render with { SourceCamera = Some(camera) }));

        internal IO<Guid> Follow(Guid session)
            => _changes.ValueIO.Map(held => {
                Guid found = Traced(held.Moved, session);
                return Conversions.Present(held.Ended.Contains(found), found);
            })
                .Bind(found => found.IsSome ? IO.pure(found) : Session.Waited(token => _turns.WaitAsync(token).ToUnit()).Map(_ => found))
                .RepeatUntil(static found => found.IsSome)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, session))));

        private static Guid Traced(HashMap<Guid, Guid> moved, Guid session)
            => moved.Find(session).Match(Some: next => Traced(moved, next), None: () => session);
    }

    private IO<Guid> Stopped(RenderObservations watch, Guid session)
        => (from active in watch.Current(session)
            from found in RenderSession.Find(active)
            from stopped in found.Traverse(static held => held.Stop).As()
            from ended in watch.Follow(session)
            from closed in when(Closes, RenderSession.Find(ended).Bind(static found => found.Traverse(static held => held.Close).As().Map(unit))).As()
            select unit) >> IO.fail<Guid>(Errors.Cancelled);

    // --- [STARTS]

    private IO<T> Started<T>(RhinoDoc doc, Func<Guid, IO<T>> finished)
        => Renderer switch {
            Renderer.Own { Engine: var engine } => EnginePipeline.Run(doc, engine, Start, Mode, Preview, finished),
            Renderer.Current => Launched(doc, Guid.Empty).Bind(finished),
            Renderer.Installed { PlugIn: var plugIn } => Launched(doc, plugIn).Bind(finished),
        };

    private IO<Guid> Launched(RhinoDoc doc, Guid renderer)
        => from before in RenderSession.Latest(Renderer, Some(doc))
           from request in Start switch {
               RenderStart.Full => IO.pure(Request(renderer, 0u, Rectangle.Empty, RegionOutput.Window)),
               RenderStart.Region region => region.Framed(doc, (port, area) =>
                   IO.lift(area).Map(rectangle => Request(renderer, port.View.RuntimeSerialNumber, rectangle, region.Output))),
           }
           from code in IO.lift(() => Native.Value<uint>(doc.RuntimeSerialNumber, result => Called(doc.RuntimeSerialNumber, request, result))).OnMainThread
           from accepted in IO.lift(((Result)code).ToFin(Renderer))
           from after in RenderSession.Latest(Renderer, Some(doc))
           from session in IO.lift(after.Map(static held => held.Id).Filter(id => before.ForAll(prior => prior.Id != id)).ToFin(Fault.Of(RhinoReason.Declined, Renderer)))
           select session;

    private rhino_render_request Request(Guid renderer, uint view, Rectangle area, RegionOutput output)
        => new() { renderer = renderer, area = area, view = view, output = (rhino_render_region_output)output, preview = Preview, scripted = Mode is RunMode.Scripted };

    private static rhino_status Called(uint document, rhino_render_request request, uint* result) => HostNative.rhino_render_start(document, &request, result);
}
