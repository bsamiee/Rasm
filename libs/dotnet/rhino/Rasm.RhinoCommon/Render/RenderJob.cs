using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Microsoft.VisualStudio.Threading;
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

[Description("What draws a picture: a renderer by its plug-in, or one this plug-in brings. The one a person chose in Rhino where nothing is named")]
public readonly union Renderer(Guid, RenderEngine) {
    public static Renderer Current => default;

    [Description("The renderer a person renders with, by its plug-in")]
    public static Preference<Guid> Chosen { get; } = Preference.Of(
        IO.lift(static () => Utilities.DefaultRenderPlugInId),
        static id => Calls.Accepted(() => Utilities.SetDefaultRenderPlugIn(id)),
        Some(ApplicationEvents.RendererChanged));

    public IO<Guid> Id
        => this switch {
            Guid plugIn => IO.pure(plugIn),
            RenderEngine => IO.lift(static () => Session.Product),
            null => Chosen.Read,
        };

    public override string ToString() => this switch { Guid plugIn => plugIn.ToString(), RenderEngine engine => engine.Caption.Local, null => nameof(Current) };
}

internal sealed record RenderCrop(RhinoView View, Size Viewport, Rectangle Area, RegionOutput Output, Size Extent) {
    internal static IO<RenderCrop> Of(RhinoDoc doc, ViewportTarget viewport, RenderRegion region, RegionOutput output, RenderSettings settings)
        => Viewports.With(doc, viewport, port => use(() => settings.SafeFrame).Bind(frame => IO.lift(() => {
            Size size = port.Viewport.Size;
            int width = settings.UseViewportSize ? size.Width : settings.ImageSize.Width;
            return region.Of(size, frame).Bind(area => {
                double height = double.Round(width * (double)area.Height / area.Width, MidpointRounding.ToEven);
                return Fault.Unless(output is not RegionOutput.Enlarged || (width > 0 && height <= int.MaxValue), RhinoReason.OutOfRange, (width, height))
                    .Map(_ => new RenderCrop(port.View, size, area, output, output is RegionOutput.Enlarged ? new Size(width, int.Max(1, (int)height)) : area.Size));
            });
        })).Bracket()).OnMainThread;

    internal Fin<CameraView> Placed(CameraView camera) => camera.Sized(Viewport).Bind(view => view.Cropped(Area)).Bind(view => view.Sized(Extent));
}

internal sealed record RenderSource(RhinoDoc Document, Option<CameraView> Camera, Option<RenderCrop> Crop) {
    internal Option<CameraView> Previous { get; init; }

    internal IO<T> WithCamera<T>(Func<CameraView, IO<T>> body) => Camera.Match(Some: IO.pure, None: () => RenderView.Rendering(Document)).Bind(body);
}

[Description("A material shown in one picture, in place of one of the model or of all of them. The model keeps its own")]
public sealed record MaterialOverride([property: Description("Makes the material, and releases it with the scope")] Func<RhinoDoc, IO<RenderMaterial>> Made) {
    public MaterialOverride(RenderMaterial material) : this(_ => IO.pure(material)) { }

    [Description("The material whose place it takes. That of every object without one")]
    public Option<Guid> Replaces { get; init; }

    [Description("Shades a new material. Colors stated in linear light are brought to the gamma of the model")]
    public static MaterialOverride Shaded(Action<Material> shade, bool linear = false)
        => new(doc =>
            from gamma in iff(linear, Lights.PreProcessGamma(doc), IO.pure(1f)).As()
            from encoded in use(static () => new Material())
            from shaded in IO.lift(() => shade(encoded))
            from colored in IO.lift(() => encoded.IsPhysicallyBased switch {
                true => ignore(encoded.PhysicallyBased.BaseColor = Color4f.ApplyGamma(encoded.PhysicallyBased.BaseColor, 1f / gamma)),
                false => ignore(encoded.DiffuseColor = RhinoTheme.ToColor(RhinoTheme.ToUnicolour(Color4f.ApplyGamma(new Color4f(encoded.DiffuseColor), 1f / gamma)))),
            })
            from render in use(() => RenderMaterial.FromMaterial(encoded, doc))
            select render);

    public static MaterialOverride Clay(float albedo = 0.8f, float roughness = 0.5f)
        => Shaded(material => {
            material.ToPhysicallyBased();
            (material.PhysicallyBased.BaseColor, material.PhysicallyBased.Roughness) = (new Color4f(albedo, albedo, albedo, 1f), roughness);
        }, linear: true);

    [Description("Shows the materials in every render of the model while something runs. One that names what it replaces goes before one that does not")]
    public static IO<T> Within<T>(RhinoDoc doc, Seq<MaterialOverride> overrides, IO<T> body)
        => (from product in IO.lift(static () => Session.Product)
            from shown in overrides.MapM(row => row.Made(doc).Map(material => (row.Replaces, Material: material)))
            let replaced = toHashMap(shown.Choose(static row => row.Replaces.Map(id => (id, row.Material))))
            let other = shown.Find(static row => row.Replaces.IsNone).Map(static row => row.Material)
            from prepared in Contents.Ready(doc, Some(shown.Map(static row => row.Material)
                + (other.IsSome ? [] : Contents.Worn(doc).Filter(worn => !replaced.ContainsKey(worn.Id)))))
            let inputs = ContentKeys.Of(nameof(MaterialOverride), stream => stream.Rows(shown,
                static (hash, row) => hash.Id(row.Replaces.IfNone(Guid.Empty)).Integer(row.Material.RenderHash)))
            from registered in new MeshProvider(
                    nameof(MaterialOverride),
                    ContentKeys.Of(nameof(MaterialOverride), stream => stream.Id(product)).Id,
                    (request, document, _) => IO.pure(Conversions.Present(request.Display.IsNone && document.RuntimeSerialNumber == doc.RuntimeSerialNumber, inputs)),
                    (_, _, _, _, previous) => IO.pure(IO.lift(() => previous.Iter(instance =>
                        (Optional(instance.Material).Bind(held => replaced.Find(held.Id)) || other).Iter(material => (instance.Material, instance.IsForcedMaterial) = (material, true))))
                        .Map(_ => previous)))
                .Register
            from ready in MeshRequest.Ready(doc, [])
            from value in body
            select value).Bracket();
}

[Description("One picture: which view, which part of it, how large and by which renderer. What is left out follows the render settings of the model, which stay as they are")]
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
                Steps = [new RenderSize(tile.Drawn.Size).Chosen, Backdrop(tile, picture, gamma)],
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
            => from ends in RenderEvents.Finished.In(doc).Within(ended =>
                   _changes.SwapIO(held => (ended.Succeeded ? held.Failed.Remove(ended.Session) : held.Failed.TryAdd(ended.Session), held.Clones, held.Closed)).Bind(_ => Changed))
               from clones in RenderEvents.WindowCloned.Within(clone =>
                   _changes.SwapIO(held => Traced(held.Clones, clone.NewSessionId) == clone.OldSessionId ? held : (held.Failed, held.Clones.AddOrUpdate(clone.OldSessionId, clone.NewSessionId), held.Closed)).Bind(_ => Changed))
               from closing in DocumentEvents.Closing.In(doc).Signal().Within(_ => _changes.SwapIO(held => (held.Failed, held.Clones, true)).Bind(_ => Changed))
               select unit;

        private IO<Unit> Changed => IO.lift(_turns.Set);

        internal Guid Id => Traced(_changes.Value.Clones, Started);

        private static Guid Traced(HashMap<Guid, Guid> clones, Guid session) {
            while (clones.TryGetValue(session, out Guid next))
                session = next;
            return session;
        }

        internal IO<Option<RenderSession>> Read => IO.lift(() => Id).Bind(RenderSession.Find);

        internal IO<Unit> Release(bool stop, bool close)
            => when(stop || close, Read.Bind(found => found.Traverse(held =>
                when(stop, held.Control(SessionControl.Stop).Map(unit)).As().Ensuring(when(close, held.Control(SessionControl.Close).Map(unit)).As())).As().Map(unit))).As();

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
            => current.Changed(RenderWindowChange.State).Within(_ => Changed)
                .Bind(_ => (from state in current.State
                            from held in _changes.ValueIO
                            from done in state.Status switch {
                                _ when held.Closed => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unavailable, current.Id)),
                                _ when Traced(held.Clones, Started) != current.Id => IO.pure(Option<RenderSession>.None),
                                _ when state.Canceled || state.Status is RenderStatus.Canceled => IO.fail<Option<RenderSession>>(Errors.Cancelled),
                                RenderStatus.Completed when !held.Failed.Contains(current.Id) => Completed(current).Map(Some),
                                _ when state.Open && !held.Failed.Contains(current.Id) =>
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
    private readonly Option<RegionOutput> _output;

    public Renderer Renderer { get; init; }
    public Option<RenderView> View { get; init; }

    [Description("The part of the view to render. The whole view without one")]
    public Option<RenderRegion> Region { get; init; }

    [Description("Where a region goes. As a picture of the stated size where one is stated, else into a window at the pixels it has in the viewport")]
    public RegionOutput Output {
        get => _output.IfNone(Size.Exists(static size => size.Pixels.IsSome) ? RegionOutput.Enlarged : RegionOutput.Window);
        init => _output = Some(value);
    }

    public Option<RenderSize> Size { get; init; }
    public Option<CameraView> Camera { get; init; }

    [Description("A border rendered around the picture, as a share of its size on each side")]
    [Range(0d, 1d)] public double Overscan { get; init; }

    [Description("Renders the picture in parts, for one larger than memory")]
    public Option<PictureTiles> Tiles { get; init; }
    public Seq<MaterialOverride> Materials { get; init; }
    public Seq<Step<RenderSettings>> Settings { get; init; }
    public RunMode Mode { get; init; } = RunMode.Scripted;
    public bool Preview { get; init; }

    [Description("Closes the render window once the picture is taken")]
    public bool Closes {
        get => _closes.IfNone(Renderer is RenderEngine && !(Region.IsSome && Output is RegionOutput.Viewport));
        init => _closes = Some(value);
    }

    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }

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

    private Option<RenderRegion> Borrowed => Region.Filter(_ => Output is not RegionOutput.Enlarged);

    private Fin<Unit> Framing => Fault.Unless(Overscan is >= 0d and <= 1d && ((Overscan is 0d && Tiles.IsNone) || Borrowed.IsNone), RhinoReason.OutOfRange, (Region, Output, Overscan, Tiles));

    private bool Moves(RenderView view)
        => Camera.IsSome || Overscan > 0d || (Region.IsSome && (Borrowed.IsNone || view.Source is RenderSettings.RenderingSources.NamedView));

    private Fin<RenderView> Selected(RenderSettings settings, bool divided = false) {
        RenderView view = RenderView.Of(settings);
        return Fault.Unless(view.Source is not RenderSettings.RenderingSources.SnapShot || !(divided || Region.IsSome || Moves(view)),
            RhinoReason.Unsupported, (view, Region, Camera, Overscan, Tiles)).Map(_ => view);
    }

    private IO<Placement> Placing(RhinoDoc doc, RenderView view, RenderSettings settings, IO<Size> extent)
        => from opening in Camera.Match(Some: camera => IO.lift(() => camera.In(doc.ModelUnits)).OnMainThread, None: () => view.Camera(doc))
           from placement in Borrowed.IsSome ? IO.pure(new Placement(Fin.Succ) { Camera = Some(opening) }) : (
               from crop in Region.Traverse(region => RenderCrop.Of(doc, view.Target, region, Output, settings)).As()
               from size in crop.Match(Some: static held => IO.pure(held.Extent), None: () => extent)
               let placed = fun((CameraView camera) => crop.Match(Some: held => held.Placed(camera), None: () => camera.Sized(size)).Bind(sized => sized.Overscanned(Overscan)))
               from framed in IO.lift(placed(opening))
               let widened = framed.Padded.Pixels != size
               let pixels = Conversions.Present(widened || crop.IsSome, framed.Padded.Pixels)
               select new Placement(camera => placed(camera).Map(static frame => frame.Padded)) {
                   Camera = Some(framed.Padded),
                   Window = Conversions.Present(widened, framed.DataWindow),
                   Pixels = pixels,
                   Steps = pixels.Map(static stated => new RenderSize(stated).Chosen).ToSeq(),
               })
           select placement;

    public IO<T> Inspect<T>(RhinoDoc doc, Func<Size, RenderSettings, IO<T>> read)
        => (from valid in IO.lift(Framing)
            from settings in use(RenderSettingsSource.Snapshot(doc))
            from edited in EditStage.InPlace<RenderSettings>().Apply(settings, Steps)
            from view in IO.lift(Selected(edited))
            from size in Region.Match(
                Some: region => RenderCrop.Of(doc, view.Target, region, Output, edited).Map(static crop => crop.Extent),
                None: () => edited.UseViewportSize ? view.ViewportSize(doc) : IO.pure(edited.ImageSize))
            from extent in Overscan > 0d ? Placing(doc, view, edited, IO.pure(size)).Map(placement => placement.Pixels.IfNone(size)) : IO.pure(size)
            from cut in IO.lift(Tiles.Traverse(tiles => tiles.Of(extent)).As())
            from divisible in IO.lift(Selected(edited, cut.Exists(static tiles => tiles.Count > 1)))
            from result in read(extent, edited)
            select result).Bracket().OnMainThread;

    [Description("The camera the picture is taken through, cut to its region and widened by its border, with the viewport it is drawn in")]
    public IO<(CameraView Camera, ViewportTarget Viewport)> Opening(RhinoDoc doc)
        => Inspect(doc, (_, settings) =>
            from view in IO.lift(Selected(settings))
            from size in settings.UseViewportSize ? view.ViewportSize(doc) : IO.pure(settings.ImageSize)
            from placement in Placing(doc, view, settings, IO.pure(size))
            from opening in IO.lift(placement.Camera.ToFin(Fault.Of(RhinoReason.Missing, view)))
            from camera in Borrowed.Match(
                Some: region => RenderCrop.Of(doc, view.Target, region, Output, settings).Bind(crop => IO.lift(crop.Placed(opening))),
                None: () => IO.pure(opening))
            select (camera, view.Target));

    // --- [RUNS]

    public static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_running).Signal();

    [Description("Every job that runs, with the render it has open. Between two tiles, and while a job begins, there is none")]
    public static IO<Seq<(RhinoDoc Document, RenderJob Job, Option<RenderSession> Session)>> Running
        => s_running.ValueIO.Bind(static running => running.AsIterable().ChooseM(static row => row.Value.Current.Map(session =>
            Optional(RhinoDoc.FromRuntimeSerialNumber(row.Key)).Map(document => (document, row.Value.Job, session)))));

    public static IO<Option<RenderSession>> Current(RhinoDoc doc)
        => IO.lift(() => s_running.Value.Find(doc.RuntimeSerialNumber)).Bind(found => found.Map(static run => run.Current).IfNone(IO.pure(Option<RenderSession>.None)));

    internal static RenderSession Described(RenderSession session)
        => toSeq(s_running.Value.Values).Choose(static run => run.Open).Find(open => open.Id == session.Id).Map(open => open.Frame(session)).IfNone(session);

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
                from placed in Placed(doc)
                from picture in IO.lift(placed.Placement.Cut(tiles))
                from value in picture.Tiles.Count is 1 ? Whole(doc, invocation, Finished) : Joined(doc, invocation, placed.Placement, picture, kept, work)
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

    private IO<(RenderView View, Placement Placement)> Placed(RhinoDoc doc)
        => RenderSettingsSource.Read(doc, settings =>
            from view in IO.lift(Selected(settings))
            from placement in Placing(doc, view, settings, RenderSize.Rendering.Read(doc))
            select (view, placement));

    private IO<T> Whole<T>(RhinoDoc doc, Invocation invocation, Func<RenderSession, IO<T>> finished)
        => from view in RenderSettingsSource.Read(doc, settings => IO.lift(Selected(settings)))
           from value in Moves(view)
               ? Placed(doc).Bind(placed => Drawn(doc, invocation, view, placed.Placement, finished))
               : Rendered(doc, invocation, view, new Placement(Fin.Succ), finished)
           select value;

    private IO<T> Drawn<T>(RhinoDoc doc, Invocation invocation, RenderView view, Placement placement, Func<RenderSession, IO<T>> finished) {
        IO<T> rendered = Rendered(doc, invocation, view, placement, finished);
        return RenderSettingsSource.Within(doc, view.Source is RenderSettings.RenderingSources.NamedView ? RenderView.Active.Chosen.Cons(placement.Steps) : placement.Steps,
            placement.Camera.Match(Some: camera => camera.Within(doc, view.Target, rendered), None: () => rendered));
    }

    private IO<T> Joined<T>(RhinoDoc doc, Invocation invocation, Placement whole, (CameraView Camera, Seq<PictureTile> Tiles) picture,
        Option<FolderPath> kept, Func<RenderedView, IO<T>> work) {
        Size size = picture.Camera.Pixels;
        return (from view in RenderSettingsSource.Read(doc, settings => IO.lift(Selected(settings, divided: true)))
                from gamma in Lights.PreProcessGamma(doc)
                from folder in kept.Match(Some: IO.pure, None: static () => Scopes.Acquired(
                    IO.lift(static () => FolderPath.From(Directory.CreateTempSubdirectory().FullName)), static scratch => IO.lift(() => Directory.Delete(scratch.To(), recursive: true))))
                from files in picture.Tiles.Map((tile, index) => (Tile: tile, Index: index)).MapM(row => Finished(view, gamma, folder, row.Tile, row.Index).Map(path => (row.Tile, Path: path)))
                from frames in files.MapM(static row => use(FrameFile.Open(row.Path)).Bind(frame =>
                    IO.lift(Fault.Unless(frame.Size == row.Tile.Drawn.Size, RhinoReason.Mismatched, (row.Path, frame.Size)).Map(_ => (row.Tile, (IRenderedFrame)frame)))))
                from joined in IO.lift(IRenderedFrame.Joined(size, frames))
                from previous in IO.lift(() => PreviousCamera.Traverse(earlier => whole.Placed(earlier.In(picture.Camera.Unit))).As())
                from value in work(new RenderedView(joined, doc, picture.Camera) { Time = Time, PreviousCamera = previous, Window = whole.Window })
                select value).Bracket();

        IO<FilePath> Finished(RenderView view, float gamma, FolderPath folder, PictureTile tile, int index)
            => from path in IO.lift(TileFile(folder, tile, size))
               from done in IO.lift(() => File.Exists(path.To()))
               from written in unless(done, IO.lift(whole.Of(tile, size, gamma)).Bind(placement =>
                   Drawn(doc, invocation with { Tile = Some((index, picture.Tiles.Count)) }, view, placement, session =>
                       FilePublication.WritePath(path, target => session.Frame.Write(target), durability: Durability.Content)))).As()
               select path;
    }

    // --- [TILES]

    private static Fin<FilePath> TileFile(FolderPath folder, PictureTile tile, Size picture)
        => NamePart.From($"{picture.Width}x{picture.Height} {tile.Drawn.Width}x{tile.Drawn.Height}+{tile.Drawn.X}+{tile.Drawn.Y}").Map(name => folder[name, FrameFile.Extension]);

    internal static Step<RenderSettings> Backdrop(PictureTile tile, Size picture, float gamma)
        => Step.Write<RenderSettings>(settings => IO.lift(() => Backed(settings, tile.Drawn, picture, gamma)));

    private static Fin<Unit> Backed(RenderSettings settings, Rectangle drawn, Size picture, float gamma) {
        Color4f top = Color4f.ApplyGamma(new Color4f(settings.BackgroundColorTop), gamma);
        Color4f bottom = Color4f.ApplyGamma(new Color4f(settings.BackgroundColorBottom), gamma);
        return settings switch { { TransparentBackground: true } or { BackgroundStyle: BackgroundStyle.SolidColor or BackgroundStyle.Environment } => unit,
            { BackgroundStyle: BackgroundStyle.Gradient } => ignore((settings.BackgroundColorTop, settings.BackgroundColorBottom) = (Between(drawn.Top), Between(drawn.Bottom))),
            _ => Fault.Of(RhinoReason.Unsupported, settings.BackgroundStyle),
        };

        Color Between(int row) => RhinoTheme.ToColor(RhinoTheme.ToUnicolour(Color4f.ApplyGamma(top.BlendTo((float)row / picture.Height, bottom), 1f / gamma)));
    }

    // --- [SESSIONS]

    private IO<T> Rendered<T>(RhinoDoc doc, Invocation invocation, RenderView view, Placement placement, Func<RenderSession, IO<T>> finished) {
        IO<T> start = (
            from scope in IO.env
            from crop in Borrowed.Traverse(region => RenderSettingsSource.Read(doc, settings => RenderCrop.Of(doc, view.Target, region, Output, settings))).As()
            let placed = crop.Map<Func<CameraView, Fin<CameraView>>>(static held => held.Placed).IfNone(() => placement.Placed)
            from camera in crop.Match(
                Some: held => placement.Camera.Match(Some: IO.pure, None: () => CameraView.Read(doc, view.Target)).Bind(opening => IO.lift(held.Placed(opening))).Map(Some),
                None: () => IO.pure(placement.Camera))
            from previous in IO.lift(() => PreviousCamera.Traverse(earlier => placed(earlier.In(doc.ModelUnits))).As()).OnMainThread
            let source = new RenderSource(doc, camera, crop) { Previous = previous }
            let watch = new RenderWatch(session => session with {
                Job = Some(this),
                Tile = invocation.Tile,
                SourceCamera = camera,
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
            select value).Bracket();
        return Materials.IsEmpty ? Contents.Ready(doc) >> start : MaterialOverride.Within(doc, Materials, start);
    }

    private IO<T> Started<T>(RenderSource source, Func<Guid, IO<T>> finished)
        => Renderer is RenderEngine engine
            ? EnginePipeline.Run(source, engine, Mode, Preview, finished)
            : IO.lift(() => {
                rhino_render_request request = new() {
                    renderer = Renderer is Guid plugIn ? plugIn : Guid.Empty,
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
