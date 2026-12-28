using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render;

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
        Some(ApplicationEvents.RendererChanged));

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

    [Description("The camera a render from here draws with, cropped to the region it renders")]
    public IO<CameraView> Opening(RhinoDoc doc, Option<CameraView> camera = default) => Within(doc, camera, static source => source.WithCamera<CameraView>(IO.pure));

    internal IO<T> Within<T>(RhinoDoc doc, Option<CameraView> camera, Func<RenderSource, IO<T>> render)
        => this switch {
            Full => render(new RenderSource(doc, this, camera, None)),
            Region region => region.Framed(doc, doc, (port, area) =>
                from crop in IO.lift(area)
                from opening in camera.Match(Some: IO.pure, None: () => CameraSource.Read(doc, port))
                from framed in IO.lift(crop.Placed(opening))
                from result in render(new RenderSource(doc, this, Some(framed), Some(crop)))
                select result),
        };
}

internal sealed record RenderCrop(RhinoView View, Size Viewport, Rectangle Area, RegionOutput Output, Size Extent) {
    internal Fin<CameraView> Placed(CameraView camera) => camera.Sized(Viewport).Bind(view => view.Cropped(Area));
}

internal sealed record RenderSource(RhinoDoc Document, RenderStart Start, Option<CameraView> Camera, Option<RenderCrop> Crop) {
    internal Option<CameraView> Previous { get; init; }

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
                false => ignore(encoded.DiffuseColor = RhinoTheme.ToColor(Color4f.ApplyGamma(new Color4f(encoded.DiffuseColor), 1f / gamma).ToUnicolour())),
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

public sealed record JobSnapshot(RhinoDoc Document, RenderJob Job, Option<RenderSession> Session, Option<RenderSessionState> State) {
    public Option<(int Index, int Count)> Tile { get; init; }
}

public sealed unsafe record RenderJob {
    private sealed record Placement(Func<CameraView, Fin<CameraView>> Placed) {
        internal Option<CameraView> Camera { get; init; }
        internal Option<Rectangle> Window { get; init; }
        internal Option<Size> Pixels { get; init; }
        internal Seq<Step<RenderSettings>> Steps { get; init; }
        internal bool Closes { get; init; }

        internal Fin<(CameraView Camera, Seq<PictureTile> Tiles)> Cut(PictureTiles tiles)
            => Camera.ToFin(Fault.Of(RhinoReason.Missing, nameof(CameraView))).Bind(camera => tiles.Of(camera.Pixels).Map(cut => (camera, cut)));

        internal Fin<Placement> Of(PictureTile tile, Size picture, float gamma)
            => Camera.Traverse(camera => camera.Cropped(tile.Drawn)).As().Map(cropped => new Placement(view => Placed(view).Bind(whole => whole.Cropped(tile.Drawn))) {
                Camera = cropped,
                Pixels = Some(tile.Drawn.Size),
                Steps = [new RenderSize.Fixed(tile.Drawn.Size).Chosen, Backdrop(tile, picture, gamma)],
                Closes = true,
            });
    }

    private sealed record Invocation(RenderJob Job, CancellationTokenSource Scope) {
        internal Option<(int Index, int Count)> Tile { get; init; }
        internal Option<RenderWatch> Open { get; init; }
        internal IO<Option<RenderSession>> Current => Open.Map(static watch => watch.Read).IfNone(IO.pure(Option<RenderSession>.None));
    }

    private sealed record RenderWatch(Func<RenderSession, RenderSession> Frame) {
        private readonly Atom<(HashSet<Guid> Failed, HashMap<Guid, Guid> Clones, bool Closed)> _changes = Atom((HashSet<Guid>(), HashMap<Guid, Guid>(), false));
        private readonly AsyncAutoResetEvent _turns = new();

        internal Guid Started { get; init; }
        internal Option<Size> Pixels { get; init; }

        internal IO<Unit> Listen(RhinoDoc doc)
            => from ends in RenderingEvent.Events.Of<RenderingEvent.Finished>().In(doc).Within(ended =>
                   _changes.SwapIO(held => (ended.Succeeded ? held.Failed.Remove(ended.Session) : held.Failed.TryAdd(ended.Session), held.Clones, held.Closed)).Bind(_ => Changed))
               from clones in RenderingEvent.Events.Of<RenderingEvent.Cloned>().WithHeadless().Within(clone =>
                   _changes.SwapIO(held => Traced(held.Clones, clone.To) == clone.From ? held : (held.Failed, held.Clones.AddOrUpdate(clone.From, clone.To), held.Closed)).Bind(_ => Changed))
               from closing in DocumentEvents.Closing.In(doc).Signal().Within(_ => _changes.SwapIO(held => (held.Failed, held.Clones, true)).Bind(_ => Changed))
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

        private IO<RenderSession> Completed(RenderSession session)
            => session.Frame.Size.Bind(size => IO.lift(Fault.Unless(Viewports.Fits(session.DataWindow, size) && Pixels.ForAll(pixels => pixels == size),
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
    public Option<PictureTiles> Tiles { get; init; }
    public Seq<Step<RenderSettings>> Settings { get; init; }

    public bool Closes {
        get => _closes.IfNone(Renderer is Renderer.Own && Start is not RenderStart.Region { Output: RegionOutput.Viewport });
        init => _closes = Some(value);
    }

    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<MaterialOverride> Material { get; init; }

    internal Seq<Step<RenderSettings>> Steps => [.. View.Map(static view => view.Chosen).ToSeq(), .. Size.Map(static size => size.Chosen).ToSeq(), .. Settings];

    public RenderJob At(JobFrame frame, Option<CameraView> previous = default)
        => this with {
            Camera = frame.Camera || Camera,
            Settings = Settings + frame.Settings,
            Time = frame.Time || Time,
            PreviousCamera = previous || PreviousCamera || frame.Camera,
        };

    // --- [FRAMING]

    public IO<Size> Extent(RhinoDoc doc) => Inspect(doc, static (pixels, _) => IO.pure(pixels));

    public Fin<Size> Largest(Size picture)
        => Tiles.Match(Some: tiles => tiles.Of(picture).Map(static cut => cut.Fold(new Size(1, 1), static (largest, tile) =>
                new Size(int.Max(largest.Width, tile.Drawn.Width), int.Max(largest.Height, tile.Drawn.Height)))),
            None: Fin<Size> () => picture);

    private Fin<Unit> Framing => Fault.Unless(Overscan is >= 0d and <= 1d && ((Overscan is 0d && Tiles.IsNone) || Start is RenderStart.Full), RhinoReason.OutOfRange, (Start, Overscan, Tiles));

    private bool Moves => Camera.IsSome || Overscan > 0d;

    private Fin<RenderView> Selected(RenderSettings settings, bool moves)
        => RenderView.Of(settings).Bind(view => Fault.Unless(Start is RenderStart.Region || !moves || view is not RenderView.Snapshot,
            RhinoReason.Unsupported, (view, Camera, Overscan, Tiles)).Map(_ => view));

    private IO<Placement> Placing(RhinoDoc doc, RenderView view, IO<Size> extent)
        => Camera.Match(Some: camera => IO.lift(() => camera.In(doc.ModelUnits)).OnMainThread, None: () => view.Camera.Read(doc))
            .Bind(opening => Start is RenderStart.Region ? IO.pure(new Placement(Fin.Succ) { Camera = Some(opening) }) :
                from size in extent
                from framed in IO.lift(opening.Sized(size).Bind(camera => camera.Overscanned(Overscan)))
                let pixels = Conversions.Present(framed.Padded.Pixels != size, framed.Padded.Pixels)
                select new Placement(camera => camera.Sized(size).Bind(sized => sized.Overscanned(Overscan)).Map(static frame => frame.Padded)) {
                    Camera = Some(framed.Padded),
                    Window = pixels.Map(_ => framed.DataWindow),
                    Pixels = pixels,
                    Steps = pixels.Map(static fixedSize => new RenderSize.Fixed(fixedSize).Chosen).ToSeq(),
                });

    public IO<T> Inspect<T>(RhinoDoc doc, Func<Size, RenderSettings, IO<T>> read)
        => (from valid in IO.lift(Framing)
            from settings in use(RenderSettingsSource.Snapshot(doc))
            from edited in EditStage.InPlace<RenderSettings>().Apply(settings, Steps)
            from view in IO.lift(Selected(edited, Moves))
            from size in Start switch {
                RenderStart.Full => edited.UseViewportSize ? view.ViewportSize(doc) : IO.pure(edited.ImageSize),
                RenderStart.Region region => region.Framed(doc, new RenderSettingsSource.Detached(edited), static (_, area) => IO.lift(area.Map(static crop => crop.Extent))),
            }
            from extent in Overscan > 0d ? Placing(doc, view, IO.pure(size)).Map(placement => placement.Pixels.IfNone(size)) : IO.pure(size)
            from cut in IO.lift(Tiles.Traverse(tiles => tiles.Of(extent)).As())
            from divisible in IO.lift(Selected(edited, Moves || cut.Exists(static tiles => tiles.Count > 1)))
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
            select Optional(RhinoDoc.FromRuntimeSerialNumber(row.Key)).Map(document => new JobSnapshot(document, row.Value.Job, session, state) { Tile = row.Value.Tile })));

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
        => IO.lift(Fault.Unless(Tiles.IsNone, RhinoReason.Unsupported, Tiles)) >> Held(doc, invocation => Whole(doc, invocation, finished));

    public IO<T> Render<T>(RhinoDoc doc, Func<RenderedView, IO<T>> work, Option<FolderPath> kept = default) {
        return Held(doc, invocation => Tiles.Match(
            None: () => Whole(doc, invocation, Finished),
            Some: tiles =>
                from view in Viewed(doc)
                from placement in Placing(doc, view, RenderFraming.Extent.Read(doc))
                from picture in IO.lift(placement.Cut(tiles))
                from value in picture.Tiles.Count is 1 ? Whole(doc, invocation, Finished) : Joined(doc, invocation, placement, picture, kept, work)
                select value));

        IO<T> Finished(RenderSession session) => RenderedView.Of(doc, this, session).Bind(work);
    }

    private IO<T> Held<T>(RhinoDoc doc, Func<Invocation, IO<T>> body)
        => (from valid in IO.lift(Framing)
            from parent in IO.env
            from scope in use(() => EnvIO.New(token: parent.Token))
            let serial = doc.RuntimeSerialNumber
            let invocation = new Invocation(this, scope.Source)
            from held in Scopes.Acquired(s_running.SwapIO(jobs => jobs.TryAdd(serial, invocation))
                    .Bind(jobs => IO.lift(jobs.Find(serial).Filter(active => ReferenceEquals(active, invocation)).ToFin(Fault.Of(RhinoReason.Taken, serial)))),
                _ => s_running.SwapIO(jobs => jobs.Remove(serial)).Map(unit))
            from result in RenderSettingsSource.Within(doc, Steps, body(held)).Scoped(Some(scope))
            select result).Bracket();

    private IO<RenderView> Viewed(RhinoDoc doc, bool moves = false) => RenderSettingsSource.Read(doc, settings => IO.lift(Selected(settings, moves || Moves)));

    private IO<T> Whole<T>(RhinoDoc doc, Invocation invocation, Func<RenderSession, IO<T>> finished)
        => !Moves ? Rendered(doc, invocation, new Placement(Fin.Succ), finished) :
            from view in Viewed(doc)
            from placement in Placing(doc, view, RenderFraming.Extent.Read(doc))
            from value in Placed(doc, invocation, view, placement, finished)
            select value;

    private IO<T> Placed<T>(RhinoDoc doc, Invocation invocation, RenderView view, Placement placement, Func<RenderSession, IO<T>> finished) {
        ViewportTarget target = Start is RenderStart.Region region ? region.Viewport : view.Target;
        Seq<Step<RenderSettings>> steps = Start is RenderStart.Full && view is RenderView.Named ? new RenderView.Active().Chosen.Cons(placement.Steps) : placement.Steps;
        IO<T> rendered = Rendered(doc, invocation, placement, finished);
        return RenderSettingsSource.Within(doc, steps, placement.Camera.Match(Some: camera => camera.Within(doc, target, rendered), None: () => rendered));
    }

    private IO<T> Joined<T>(RhinoDoc doc, Invocation invocation, Placement whole, (CameraView Camera, Seq<PictureTile> Tiles) picture,
        Option<FolderPath> kept, Func<RenderedView, IO<T>> work) {
        Size size = picture.Camera.Pixels;
        return (from view in Viewed(doc, moves: true)
                from gamma in Lights.PreProcessGamma(doc)
                from folder in kept.Match(Some: IO.pure, None: static () => Scopes.Acquired(
                    IO.lift(static () => FolderPath.From(Directory.CreateTempSubdirectory().FullName)), static scratch => IO.lift(() => Directory.Delete(scratch.To(), recursive: true))))
                from files in picture.Tiles.Map((tile, index) => (Tile: tile, Index: index)).MapM(row => Finished(view, gamma, folder, row.Tile, row.Index).Map(path => (row.Tile, Path: path)))
                from frames in files.MapM(static row => use(FrameFile.Open(row.Path)).Bind(frame =>
                    IO.lift(Fault.Unless(frame.Size == row.Tile.Drawn.Size, RhinoReason.Mismatched, (row.Path, frame.Size)).Map(_ => (row.Tile, (IRenderedFrame)frame)))))
                from joined in IO.lift(TiledFrame.Of(size, frames))
                from previous in IO.lift(() => PreviousCamera.Traverse(earlier => whole.Placed(earlier.In(picture.Camera.Unit))).As())
                from value in work(new RenderedView(joined, doc, picture.Camera) { Time = Time, PreviousCamera = previous, Window = whole.Window })
                select value).Bracket();

        IO<FilePath> Finished(RenderView view, float gamma, FolderPath folder, PictureTile tile, int index)
            => from path in IO.lift(TileFile(folder, tile, size))
               from done in IO.lift(() => File.Exists(path.To()))
               from written in unless(done, IO.lift(whole.Of(tile, size, gamma)).Bind(placement =>
                   Placed(doc, invocation with { Tile = Some((index, picture.Tiles.Count)) }, view, placement, session =>
                       FilePublication.WritePath(path, target => session.Frame.Write(new FrameSave.Frame(), target), durability: Durability.Content)))).As()
               select path;
    }

    // --- [TILES]

    private static Fin<FilePath> TileFile(FolderPath folder, PictureTile tile, Size picture)
        => NamePart.From($"{picture.Width}x{picture.Height} {tile.Drawn.Width}x{tile.Drawn.Height}+{tile.Drawn.X}+{tile.Drawn.Y}").Map(name => folder[name, new FrameSave.Frame().Extension]);

    internal static Step<RenderSettings> Backdrop(PictureTile tile, Size picture, float gamma)
        => Step.Write<RenderSettings>(settings => IO.lift(() => Backed(settings, tile.Drawn, picture, gamma)));

    private static Fin<Unit> Backed(RenderSettings settings, Rectangle drawn, Size picture, float gamma) {
        Color4f top = Color4f.ApplyGamma(new Color4f(settings.BackgroundColorTop), gamma);
        Color4f bottom = Color4f.ApplyGamma(new Color4f(settings.BackgroundColorBottom), gamma);
        return settings switch { { TransparentBackground: true } or { BackgroundStyle: BackgroundStyle.SolidColor or BackgroundStyle.Environment } => unit,
            { BackgroundStyle: BackgroundStyle.Gradient } => ignore((settings.BackgroundColorTop, settings.BackgroundColorBottom) = (Between(drawn.Top), Between(drawn.Bottom))),
            _ => Fault.Of(RhinoReason.Unsupported, settings.BackgroundStyle),
        };

        Color Between(int row) => RhinoTheme.ToColor(Color4f.ApplyGamma(top.BlendTo((float)row / picture.Height, bottom), 1f / gamma).ToUnicolour());
    }

    // --- [SESSIONS]

    private IO<T> Rendered<T>(RhinoDoc doc, Invocation invocation, Placement placement, Func<RenderSession, IO<T>> finished) {
        IO<T> start = Start.Within(doc, placement.Camera, opened => (
            from scope in IO.env
            let placed = opened.Crop.Map<Func<CameraView, Fin<CameraView>>>(static crop => crop.Placed).IfNone(() => placement.Placed)
            from previous in IO.lift(() => PreviousCamera.Traverse(view => placed(view.In(doc.ModelUnits))).As()).OnMainThread
            let source = opened with { Previous = previous }
            let watch = new RenderWatch(session => session with {
                SourceCamera = source.Camera,
                DataWindow = placement.Window.IfNone(session.DataWindow),
                Placed = placed,
            }) { Pixels = placement.Pixels }
            from events in watch.Listen(doc)
            from value in Started(source, started => {
                RenderWatch active = watch with { Started = started };
                return (s_running.SwapIO(jobs => jobs.SetItem(doc.RuntimeSerialNumber, invocation with { Open = Some(active) }))
                    >> active.Follow.Bind(finished).Scoped(Some(scope)))
                    .Ensuring(result => active.Release(result.IsFail && scope.Token.IsCancellationRequested, placement.Closes || Closes));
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
