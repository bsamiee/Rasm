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
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RegionOutput : uint {
    Window = (uint)rasm_rhino_render_region_output.window,
    Viewport = (uint)rasm_rhino_render_region_output.viewport,
    Enlarged = (uint)rasm_rhino_render_region_output.enlarged,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record Renderer {
    public sealed record Current : Renderer;

    public sealed record Installed(Guid PlugIn) : Renderer;

    public sealed record Own(RenderEngine Engine) : Renderer;

    public static Preference<Guid> Chosen { get; } = Preference.Of(
        IO.lift(static () => Utilities.DefaultRenderPlugInId),
        static id => Products.Accepted(() => Utilities.SetDefaultRenderPlugIn(id)),
        Some(HostEvent.Of<EventHandler, EventArgs>(static handler => RhinoApp.RendererChanged += handler, static handler => RhinoApp.RendererChanged -= handler,
            static deliver => (_, args) => deliver(args)).Signal));

    public IO<Guid> Id
        => this switch {
            Current => Chosen.Read,
            Installed { PlugIn: var plugIn } => IO.pure(plugIn),
            Own => IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Id)),
        };
}

public closed record RenderStart {
    public sealed record Full : RenderStart;

    public sealed record Region(ViewportTarget Viewport, RenderRegion Area, RegionOutput Output = RegionOutput.Window) : RenderStart;
}

public sealed record MaterialOverride(Material Material, Guid Provider) {
    public bool Linear { get; init; }

    public static MaterialOverride Clay(Guid provider, float albedo = 0.8f, float roughness = 0.5f) {
        Material clay = new();
        clay.ToPhysicallyBased();
        (clay.PhysicallyBased.BaseColor, clay.PhysicallyBased.Roughness) = (new Color4f(albedo, albedo, albedo, 1f), roughness);
        return new(clay, provider) { Linear = true };
    }

    public IO<T> Within<T>(RhinoDoc doc, IO<T> body)
        => (from gamma in iff(Linear, Lights.PreProcessGamma(doc), IO.pure(1f)).As()
            from encoded in use(() => new Material(Material))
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

    private static readonly Atom<HashMap<uint, RenderJob>> s_running = Atom(HashMap<uint, RenderJob>());

    public Renderer Renderer { get; init; } = new Renderer.Current();

    public RenderStart Start { get; init; } = new RenderStart.Full();

    public RunMode Mode { get; init; } = RunMode.Scripted;

    public bool Preview { get; init; }

    public Option<RenderView> View { get; init; }

    public Option<RenderSize> Size { get; init; }

    [Range(0d, 1d)] public double Overscan { get; init; }

    public Seq<Step<RenderSettings>> Settings { get; init; }

    public bool Closes { get; init; } = true;

    public Option<NodaTime.Duration> Time { get; init; }

    public Option<MaterialOverride> Material { get; init; }

    internal Seq<Step<RenderSettings>> Steps => [.. View.Map(static view => view.Chosen).ToSeq(), .. Size.Map(static size => size.Chosen).ToSeq(), .. Settings];

    public static Option<RenderJob> Running(RhinoDoc doc) => s_running.Value.Find(doc.RuntimeSerialNumber);

    // --- [RUNS]

    public IO<T> Run<T>(RhinoDoc doc, Func<RenderSession, IO<T>> finished)
        => RenderSettingsSource.Within(doc, Steps, Overscan switch {
            > 0d => Overscanned(doc, finished),
            _ => Rendered(doc, None, finished),
        });

    private IO<T> Overscanned<T>(RhinoDoc doc, Func<RenderSession, IO<T>> finished)
        => from aim in IO.lift(View.IfNone(new RenderView.Active()) switch {
            RenderView.Active => Aimed(new ViewportTarget.Active()),
            RenderView.Specific { Viewport: var name } => Aimed(new ViewportTarget.Named(name)),
            RenderView.Named => Aimed(new ViewportTarget.Active(), new RenderView.Active().Chosen),
            RenderView.Snapshot snapshot => Fin.Fail<(ViewportTarget Target, Seq<Step<RenderSettings>> Steps)>(Fault.Of(RhinoReason.Unsupported, (snapshot, Overscan))),
        })
           from camera in new CameraSource.Rendered(View).Read(doc)
           from extent in RenderFraming.Extent.Read(doc)
           let padded = camera.Sized(extent).Overscanned(Overscan)
           from value in RenderSettingsSource.Within(doc, [.. aim.Steps, new RenderSize.Fixed(padded.Padded.Pixels).Chosen],
               padded.Padded.Within(doc, aim.Target, Rendered(doc, Some(padded.DataWindow), finished)))
           select value;

    private static Fin<(ViewportTarget Target, Seq<Step<RenderSettings>> Steps)> Aimed(ViewportTarget target, params Seq<Step<RenderSettings>> steps) => (target, steps);

    private IO<T> Rendered<T>(RhinoDoc doc, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => Material.Fold(Watched(doc, window, finished), (body, material) => material.Within(doc, body));

    private IO<T> Watched<T>(RhinoDoc doc, Option<Rectangle> window, Func<RenderSession, IO<T>> finished)
        => (from watch in atomIO((Ended: HashSet<Guid>(), Moved: HashMap<Guid, Guid>()))
            from turns in IO.lift(static () => new AsyncAutoResetEvent())
            from ends in RenderingEvent.Events.Of<RenderingEvent.Finished>()
                .Within(ended => IO.lift(() => ignore(watch.Swap(held => (held.Ended.TryAdd(ended.Session), held.Moved)))) >> IO.lift(turns.Set))
            from clones in RenderingEvent.Events.Of<RenderingEvent.Cloned>()
                .Within(cloned => IO.lift(() => ignore(watch.Swap(held => (held.Ended, held.Moved.AddOrUpdate(cloned.From, cloned.To))))) >> IO.lift(turns.Set))
            from listed in IO.lift(() => s_running.Swap(jobs => jobs.AddOrUpdate(doc.RuntimeSerialNumber, this)))
            from started in Started(doc).Finally(IO.lift(() => s_running.Swap(jobs => jobs.Remove(doc.RuntimeSerialNumber))))
            from ended in (Followed(watch, turns, started) | @catch(static error => error.Is(Errors.Cancelled), _ => Stopped(watch, turns, started))).As()
            from session in RenderSession.Find(ended).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, ended))))
            from value in (from state in session.State
                           from live in IO.lift(Fin<Unit> () => state switch { { Canceled: true } or { Status: RenderStatus.Canceled } => Errors.Cancelled,
                               { Status: RenderStatus.Failed or RenderStatus.Aborted } => Fault.Of(RhinoReason.Unfinished, (session.Id, state.Status)),
                               _ => unit,
                           })
                           from result in finished(window.Match(Some: held => session with { DataWindow = held }, None: () => session))
                           select result).Finally(when(Closes, session.Close).As())
            select value).Bracket();

    private static IO<Guid> Followed(Atom<(HashSet<Guid> Ended, HashMap<Guid, Guid> Moved)> watch, AsyncAutoResetEvent turns, Guid session)
        => IO.lift(() => Traced(watch.Value, session))
            .Bind(found => found.Match(
                Some: static held => IO.pure(Some(held)),
                None: () => Session.Waited(token => turns.WaitAsync(token).ToUnit()).Map(static _ => Option<Guid>.None)))
            .RepeatUntil(static found => found.IsSome)
            .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, session))));

    private static Option<Guid> Traced((HashSet<Guid> Ended, HashMap<Guid, Guid> Moved) watch, Guid session)
        => watch.Moved.Find(session).Match(Some: moved => Traced(watch, moved), None: () => Conversions.Present(watch.Ended.Contains(session), session));

    private static IO<Guid> Stopped(Atom<(HashSet<Guid> Ended, HashMap<Guid, Guid> Moved)> watch, AsyncAutoResetEvent turns, Guid session)
        => (from found in RenderSession.Find(session)
            from stopped in found.Traverse(static held => held.Stop).As()
            from ended in Followed(watch, turns, session)
            from last in RenderSession.Find(ended)
            from closed in last.Traverse(static held => held.Close).As()
            select unit).Uninterruptible() >> IO.fail<Guid>(Errors.Cancelled);

    // --- [STARTS]

    private IO<Guid> Started(RhinoDoc doc)
        => Renderer switch {
            Renderer.Own { Engine: var engine } => EnginePipeline.Render(doc, engine, Start, Mode, Preview)
                .Bind(started => IO.lift(started.Command.ToFin(engine).Map(_ => started.Session))),
            Renderer.Current or Renderer.Installed =>
                from before in RenderSession.Latest(Renderer)
                from request in Requested(doc)
                from code in IO.lift(() => Native.Value<uint>(doc.RuntimeSerialNumber, result => Launched(doc.RuntimeSerialNumber, request, result))).OnMainThread
                from accepted in IO.lift(((Result)code).ToFin(Renderer))
                from after in RenderSession.Latest(Renderer)
                from session in IO.lift(after.Map(static held => held.Id).Filter(id => before.ForAll(prior => prior.Id != id)).ToFin(Fault.Of(RhinoReason.Declined, Renderer)))
                select session,
        };

    private IO<rasm_rhino_render_request> Requested(RhinoDoc doc)
        => Start switch {
            RenderStart.Full => IO.pure(Request(0u, Rectangle.Empty, RegionOutput.Window)),
            RenderStart.Region { Viewport: var viewport, Area: var area, Output: var output } => Viewports.With(doc, viewport, row => RenderSettingsSource
                .Read(doc, scope => use(() => scope.Settings.SafeFrame).Bind(frame => IO.lift(area.Of(row.Viewport.Size, frame))).Bracket())
                .Map(region => Request(row.View.RuntimeSerialNumber, region, output))),
        };

    private rasm_rhino_render_request Request(uint view, Rectangle area, RegionOutput output)
        => new() {
            renderer = Renderer switch {
                Renderer.Installed { PlugIn: var plugIn } => plugIn,
                Renderer.Current or Renderer.Own => Guid.Empty,
            },
            area = area,
            view = view,
            output = (rasm_rhino_render_region_output)output,
            preview = Preview,
            scripted = Mode is RunMode.Scripted,
        };

    private static rasm_rhino_status Launched(uint document, rasm_rhino_render_request request, uint* result) => HostNative.rasm_rhino_render_start(document, &request, result);
}
