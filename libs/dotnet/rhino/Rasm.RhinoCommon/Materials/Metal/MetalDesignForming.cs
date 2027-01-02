using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Runtime.Versioning;
using System.Threading.Channels;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class MetalDesignForming(TimeProvider clock) : DesignForming {
    public NodaTime.Duration Response { get; init; } = NodaTime.Duration.FromMilliseconds(50);

    public int CoarsestSpacing { get; init => field = int.Clamp(value, 1, TexturePool.MaximumExtent); } = 4;

    public override Option<IO<IRenderer>> Renderer => Some(Scopes.Acquired(MetalRenderer.Default).Map<IRenderer>(static renderer => renderer));

    public override IO<MaterialLibrary> Library(MaterialDesign design) => MetalMaterials.For(design).Map<MaterialLibrary>(static library => library);

    public override IO<MaterialLibrary> Open(Seq<string> shaderLibraries)
        => IO.lift(static () => Optional(MTLDevice.SystemDefault)).Bind(device => MetalMaterials.Open(device, shaderLibraries: shaderLibraries)).Map<MaterialLibrary>(static library => library);

    public override Option<IO<ISurfacePainter>> Painter(RhinoDoc document) => Some(MaterialPainter.Open(document, clock, this));

    public override IO<PixelFrame> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in use(MetalMaterials.For(design))
            from scene in IO.lift(() => Scene(design, asked))
            let sampling = asked.Samples.Map(static samples => new SceneSampling { Samples = samples }).IfNone(static () => new SceneSampling())
            let shown = asked.Shown is { } show ? new Func<SceneFrame, IO<Unit>>(frame => frame.Pixels.Bind(show)) : null
            from drawn in asked.Subject.Match(
                Some: subject => library.Scenes.Follow(subject, scene, asked.Extent, shown, sampling),
                None: () => library.Scenes.Draw(scene, asked.Extent, sampling, shown: shown).Map(static frame => Some(frame)))
            from frame in use(IO.lift(drawn.ToFin(Errors.Cancelled)))
            from picture in frame.Pixels
            select picture).Bracket();

    private static Fin<MaterialScene> Scene(MaterialDesign design, DesignPicture asked) {
        MaterialScene sample = MaterialScene.Swatch(design, asked.Width, asked.Extent, asked.Margin);
        MaterialScene scene = asked.Lighting.Map(setup => sample with {
            Light = SceneLighting.Of(setup.Placed(Matrix4x4.Identity)) with { Unit = Some(UnitsNet.Length.FromMeters(1d)) },
        }).IfNone(sample);
        return asked.Orthographic
            ? ViewWindow.Centered((float)asked.Width.Meters.ToDouble(), asked.Extent).Map(window => scene with {
                Cameras = [new Camera(Matrix4x4.CreateTranslation(Vector3.UnitZ), new LensProjection.Orthographic(asked.Extent, window), None)],
            })
            : scene;
    }
}

[SupportedOSPlatform("macos")]
internal sealed class MaterialPainter : ISurfacePainter {
    private sealed record Laying(Seq<ReachedSurface> Surfaces, HashMap<Guid, TexturePlacement> Mappings, TextureProjection Projection, UnitsNet.Length Width) {
        internal bool Translucent { get; init; }
    }

    private sealed record Subject(MaterialDesign Design, MaterialDomain.Tile Domain, Laying Laid, float Depth);
    private sealed record Wanted(Option<Subject> Subject, HashMap<Guid, ulong> Views);
    private sealed record Former(TexturePool Textures, MaterialDomain.Tile Domain, MaterialSampler Sampler);
    private sealed record Sample(System.Drawing.Point First, int Spacing, MaterialPoints Points);
    private sealed record Look(ShadingSnapshot Snapshot, Option<Sample> Seen);
    private sealed record Shown(ulong Generation, Subject Subject, int Spacing);

    private static readonly Seq<TextureLane> s_lit = (Seq(MaterialProperty.CoatHeight, MaterialProperty.Sky, MaterialProperty.Visibility)
        + material_texel.Properties.Filter(static property => (int)property * sizeof(float) < Unsafe.SizeOf<shading_surface_properties>()
            || property is MaterialProperty.Height or MaterialProperty.Slope or MaterialProperty.SlopeVariance or MaterialProperty.SlopeCovariance
                or MaterialProperty.CoatSlope or MaterialProperty.CoatSlopeVariance or MaterialProperty.CoatSlopeCovariance or MaterialProperty.SpreadSlope
                or MaterialProperty.GlintDensity or MaterialProperty.GlintRoughness))
        .Distinct().Bind(TextureLane.Every).Strict();

    private readonly RhinoDoc _document;
    private readonly TimeProvider _clock;
    private readonly NodaTime.Duration _response;
    private readonly Seq<int> _spacings;
    private readonly SurfaceShading _shading;
    private readonly Atom<Wanted> _wanted;
    private readonly Atom<HashMap<Guid, Shown>> _shown = Atom(HashMap<Guid, Shown>());
    private readonly Atom<Seq<TextureLane>> _varying = Atom(s_lit);
    private readonly Atom<Option<double>> _secondsPerPoint = Atom(Option<double>.None);
    private readonly Atom<Option<(Option<uint> Hash, (float Color, float Texture) Gamma)>> _lit = Atom(Option<(Option<uint> Hash, (float Color, float Texture) Gamma)>.None);
    private readonly Ref<Option<Owned<Former>>> _former = Ref(Option<Owned<Former>>.None);
    private readonly Ref<HashMap<Guid, Owned<Look>>> _looks = Ref(HashMap<Guid, Owned<Look>>());
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _finer = Ref(Option<Owned<ForkIO<Unit>>>.None);

    private MaterialPainter(RhinoDoc document, TimeProvider clock, MetalDesignForming forming, SurfaceShading shading, Atom<Wanted> wanted) {
        (_document, _clock, _response, _shading, _wanted) = (document, clock, forming.Response, shading, wanted);
        _spacings = toSeq(Range(0, int.Log2(forming.CoarsestSpacing) + 1)).Map(level => forming.CoarsestSpacing >> level).Rev().Strict();
    }

    internal static IO<ISurfacePainter> Open(RhinoDoc document, TimeProvider clock, MetalDesignForming forming)
        => from wanted in atomIO(new Wanted(None, HashMap<Guid, ulong>()))
           from shading in SurfaceShading.Open(document, change => wanted.SwapIO(held => held with {
               Views = change.kind is rhino_shading_event_kind.closed ? held.Views.Remove(change.viewport) : held.Views.AddOrUpdate(change.viewport, change.generation),
           }).Map(static _ => unit))
           let painter = new MaterialPainter(document, clock, forming, shading, wanted)
           from asked in HostEvent.Of(wanted).OpenFeed(new BoundedChannelOptions(1) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest })
           from working in Scopes.Forked(asked.ReduceIO(unit, (_, next) => painter.Followed(next).Map(static _ => Reduced.Continue(unit))))
           select (ISurfacePainter)painter;

    // --- [SURFACES]

    public IO<Seq<ReachedSurface>> Paint(MaterialAppearance appearance, Seq<ReachedSurface> surfaces, HashMap<Guid, TexturePlacement> mappings)
        => appearance is MaterialFinish finish
            ? (from design in DesignMaterial.Resolve(finish.Design, _document)
               from extent in IO.lift(PixelExtent.Validated(finish.Texels, finish.Texels))
               from stated in Stated(prior => Some(new Subject(design, finish.Tile(extent), new Laying(surfaces, mappings, finish.Projected(finish.Formed), finish.Formed) {
                   Translucent = prior.Exists(static held => held.Laid.Translucent),
               }, finish.Depth)))
               select Seq<ReachedSurface>())
            : Clear.Map(_ => surfaces);

    public IO<Unit> Clear => Stated(static _ => None);

    private IO<Unit> Stated(Func<Option<Subject>, Option<Subject>> change)
        => (from prior in IO.lift(() => _wanted.Value.Subject)
            let next = change(prior)
            from laid in unless(prior.Map(static held => held.Laid) == next.Map(static held => held.Laid),
                next.Match(Some: subject => Shaded(subject.Laid), None: static () => IO.pure(Seq<ShadedSurface>())).Bind(_shading.Set).Bracket()).As()
            from stated in _wanted.SwapIO(held => held with { Subject = next })
            select unit).OnMainThread;

    private IO<Seq<ShadedSurface>> Shaded(Laying laid)
        => IO.lift(() => laid.Projection.Local(_document)).Bind(shift => {
            double width = laid.Width.Meters.ToDouble();
            Transform placed = Transform.Translation(0d, width, 0d) * Transform.Diagonal(width, -width, 1d) * shift;
            return laid.Surfaces.MapM(row => Mapped(laid, row.Placed).Map(mapping => new ShadedSurface(row, mapping, placed, laid.Translucent)));
        });

    private static IO<TextureMapping> Mapped(Laying laid, PlacedObject owner)
        => laid.Mappings.Find(owner.Object.Id).Map(static found => found.Mapping).Match(
            Some: IO.pure,
            None: () => TexturePlacement.Of(owner, laid.Projection is TextureProjection.Mapped { Channel: var channel } ? channel : 0).Bind(static found => found.Match(
                Some: static placed => IO.lift(() => Standing(placed)),
                None: static () => Scopes.Acquired(Calls.Of(TextureMapping.CreateSurfaceParameterMapping)))));

    private static Fin<TextureMapping> Standing(TexturePlacement placed) {
        Transform moved = placed.Local.IfNone(Transform.Identity);
        return moved.TryGetInverse(out Transform points) ? From(placed.Mapping) : Fault.Of(RhinoReason.Invalid, moved);

        TextureMapping From(TextureMapping mapping) {
            mapping.PrimitiveTransform *= points;
            mapping.NormalTransform *= moved.Transpose();
            return mapping;
        }
    }

    // --- [WORK]

    private IO<Unit> Followed(Wanted wanted)
        => Scopes.Clear(_finer) >> wanted.Subject.Match(
            Some: subject => Reported(Painted(subject, wanted.Views)),
            None: () => Forgotten(HashMap<Guid, ulong>()) >> Scopes.Clear(_former));

    private IO<Unit> Reported(IO<Unit> work)
        => work | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, nameof(MaterialPainter))) >> Clear);

    private IO<Unit> Forgotten(HashMap<Guid, ulong> kept)
        => Scopes.Clear(_looks, (view, look) => !kept.Contains(view, look.Snapshot.Generation))
            >> _shown.SwapIO(held => held.Filter((view, shown) => kept.Contains(view, shown.Generation))).Map(unit);

    private IO<Unit> Painted(Subject subject, HashMap<Guid, ulong> views)
        => from forgotten in Forgotten(views)
           from former in Formed(subject)
           from lit in use(MetalMaterials.For(subject.Design)).Bind(Lit).Bracket()
           let visible = toSeq(views.Keys).Strict()
           from first in visible.Filter(view => !_shown.Value.Find(view).Exists(held => held.Subject == subject)).Strict().IterM(view => Present(view,
               _looks.Value.Find(view).Match(Some: static held => IO.pure(held.Value), None: () => Scopes.Replace(_looks, view, Looked(former, view, None)))
                   .Bind(look => Passed(former, subject, look))))
           from finer in Scopes.Replace(_finer, Scopes.Forked(Reported(Refined(former, subject, visible))))
           select unit;

    private IO<Unit> Refined(Former former, Subject subject, Seq<Guid> views)
        => _spacings.Rev().Tail.IterM(spacing => views.Filter(view => _shown.Value.Find(view).Exists(held => held.Subject == subject && held.Spacing > spacing)).Strict()
            .IterM(view => Present(view, Looked(former, view, Some(spacing)).Bind(look => Passed(former, subject, look)).Bracket())));

    private IO<Unit> Present(Guid view, IO<Unit> work)
        => work | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined, RhinoReason.OutOfMemory, RhinoReason.Failed)
            || error.HasReason(MetalReason.OutOfMemory) || error.HasReason(MaterialReason.OutOfMemory) || error.HasReason(MaterialReason.Interrupted),
            error => Scopes.Clear(_looks, view) >> _shown.SwapIO(held => held.Remove(view)).Map(unit)
                >> unless(error.Only(RhinoReason.Missing), IO.lift(() => Session.Failed(error, nameof(MaterialPainter)))).As());

    private IO<Former> Formed(Subject subject)
        => _former.Value.Map(static held => held.Value).Filter(held => held.Domain == subject.Domain).Match(
            Some: held => unless(held.Sampler.Design == subject.Design, held.Sampler.Edit(subject.Design)).As().Map(_ => held),
            None: () => Scopes.Replace(_former,
                from library in use(MetalMaterials.For(subject.Design))
                from device in IO.lift(library.Device.ToFin(Fault.Of(RhinoReason.Unavailable, nameof(library.Device))))
                from renderer in use(MetalRenderer.For(device))
                from program in use(library.Compile(subject.Design))
                from sampler in use(program.Sampler(subject.Domain))
                select new Former(renderer.Textures, subject.Domain, sampler)));

    // --- [LIGHT]

    private IO<Unit> Lit(MetalMaterials library)
        => (from gamma in Lights.PreProcessGammas(_document)
            from environment in RenderSettingsSource.Read(_document, settings => IO.lift(() => Optional(_document.RenderEnvironments.Find(
                settings.RenderEnvironmentId(RenderSettings.EnvironmentUsage.Reflection, RenderSettings.EnvironmentPurpose.Standard)))))
            let shown = (Hash: environment.Map(static held => held.RenderHash), Gamma: gamma)
            from stated in unless(_lit.Value == Some(shown),
                from around in environment.Traverse(held => Around(held, gamma).Flatten().Bind(light => Scopes.Captured(
                    library.Scenes.Surroundings(new SceneLighting(light)), static maps => [maps.Radiance, maps.Filtered]))).As()
                from placed in _shading.Light(around)
                from kept in _lit.SwapIO(_ => Some(shown))
                select unit).As()
            select unit).Bracket().OnMainThread;

    internal static IO<IO<SceneSurroundings>> Around(RenderEnvironment environment, (float Color, float Texture) gamma)
        => IO.lift(() => Optional(environment.FindChild(environment.TextureChildSlotName) as RenderTexture)).Bind(texture => texture.Match(
            Some: held => from extent in IO.lift(PixelExtent.Validated(1_024, 512))
                          from sample in MaterialSampling.Samples(held, gamma.Texture, extent.Width, extent.Height)
                          let mode = held.GetInternalEnvironmentMappingMode()
                          select IO.lift<SceneSurroundings>(scope => new SceneSurroundings.Panorama(Picture.Of(new PixelFrame(
                              System.Drawing.Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb),
                              pixels => Seen(pixels, extent, mode, sample, scope.Token))))).OffMainThread,
            None: () => Scopes.Acquired(Calls.Of(() => environment.SimulateEnvironment(isForDataOnly: true)))
                .Map(simulation => IO.pure<SceneSurroundings>(SceneSurroundings.Backdrop.Even(MaterialSampling.Linear(new Color4f(simulation.BackgroundColor), gamma.Color)))).Bracket())).OnMainThread;

    private static void Seen(Span<float> pixels, PixelExtent extent, TextureEnvironmentMappingMode mode, Func<double, double, Vector4> sample, CancellationToken cancellation) {
        for (int y = 0; y < extent.Height; y++) {
            cancellation.ThrowIfCancellationRequested();
            (double height, double radius) = double.SinCosPi(0.5d - (y + 0.5d) / extent.Height);
            for (int x = 0; x < extent.Width; x++) {
                (double across, double ahead) = double.SinCosPi((2 * x + 1d) / extent.Width - 1d);
                Vector3d direction = new(ahead * radius, -across * radius, height);
                (RenderTexture.GetEnvironmentMappingProjection(mode, direction, out float u, out float v) ? sample(u, v) : Vector4.Zero)
                    .CopyTo(pixels[(Vector128<float>.Count * (y * extent.Width + x))..]);
            }
        }
    }

    // --- [VIEWS]

    private IO<Look> Looked(Former former, Guid view, Option<int> asked)
        => (from snapshot in _shading.Snapshot(view)
            from seen in snapshot.Read()
            from window in IO.lift(seen.Traverse(static pixels => PixelExtent.Validated(pixels.Width, pixels.Height).Map(extent => (pixels.Location, Extent: extent))).As())
            from sample in window.Bind(area => Level(former.Textures, area.Extent, asked).Map(level => (area.Location, level.Spacing, level.Extent)))
                .Traverse(level =>
                    from places in Leased(former.Textures, level.Extent, MTLPixelFormat.RGBA32Float)
                    from steps in Leased(former.Textures, level.Extent, MTLPixelFormat.RGBA16Float)
                    from read in snapshot.Read((level.Location, level.Spacing, places, steps))
                    select new Sample(level.Location, level.Spacing, new MaterialPoints(new MetalTexture(places), new MetalTexture(steps)) { Spacing = level.Spacing, Contents = snapshot.Generation })).As()
            select new Look(snapshot, sample)).RetryWhile(Schedule.Once, static error => error.Only(RhinoReason.Failed));

    private Option<(int Spacing, PixelExtent Extent)> Level(TexturePool textures, PixelExtent pixels, Option<int> asked) {
        int planes = (_varying.Value.Count + Vector128<float>.Count - 1) / Vector128<float>.Count;
        int bytes = Vector128<float>.Count * (sizeof(float) + (1 + planes) * Unsafe.SizeOf<Half>());
        long room = textures.Available / int.Max(1, _wanted.Value.Views.Count) / bytes;
        double budget = asked.IsSome ? room : _secondsPerPoint.Value.Map(rate => double.Min(room, _response.TotalSeconds / rate)).IfNone(0d);
        int limit = textures.LargestSide;
        return (asked.IsSome ? asked.ToSeq() : _spacings).Map(spacing => (Spacing: spacing, Extent: pixels.Reduced(spacing)))
            .Find(level => level.Spacing == _spacings[^1]
                || (int.Max(level.Extent.Width, level.Extent.Height) <= limit && (double)level.Extent.Width * level.Extent.Height <= budget));
    }

    private static IO<TextureLease> Leased(TexturePool textures, PixelExtent extent, MTLPixelFormat format)
        => use(IO.lift(() => textures.Leased(new TextureShape(extent, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))));

    // --- [PASSES]

    private IO<Unit> Passed(Former former, Subject subject, Look look)
        => look.Seen.ToSeq().IterM(sample => Finished(former, subject, look.Snapshot, sample).RepeatUntil(Schedule.Once, identity)
            .Bind(complete => when(complete, _shown.SwapIO(held => held.AddOrUpdate(look.Snapshot.Viewport,
                new Shown(look.Snapshot.Generation, subject, sample.Spacing))).Map(unit)).As()));

    private IO<bool> Finished(Former former, Subject subject, ShadingSnapshot snapshot, Sample sample)
        => from lanes in _varying.ValueIO
           let extent = sample.Points.Places.Extent
           from targets in toSeq(lanes.Chunk(Vector128<float>.Count)).Strict().MapM(chunk => Leased(former.Textures, extent, MTLPixelFormat.RGBA16Float)
               .Map(lease => (Lanes: toSeq(chunk).Strict(), Lease: lease)))
           from started in IO.lift(_clock.GetTimestamp)
           from view in former.Sampler.Write(sample.Points with { Planes = targets.Map(static target => new MaterialPlane(new MetalTexture(target.Lease), target.Lanes)).Strict() })
               .RetryWhile(Schedule.Once, static error => error.HasReason(MaterialReason.Interrupted))
           from elapsed in IO.lift(() => _clock.GetElapsedTime(started))
           from rated in _secondsPerPoint.SwapIO(_ => Some(elapsed.TotalSeconds / ((double)extent.Width * extent.Height)))
           let varying = s_lit.Filter(lane => view.Measure.Range(lane.Property).Exists(range => range.Varies(lane.Index)))
               .Take(NativeMethods.rhino_shading_most_maps * Vector128<float>.Count).ToFrozenSet()
           let active = targets.Filter(target => target.Lanes.Exists(varying.Contains)).Strict()
           let complete = active.Count <= NativeMethods.rhino_shading_most_maps && varying.IsSubsetOf(lanes)
           from kept in _varying.SwapIO(_ => s_lit.Filter(varying.Contains).Strict())
           let heights = view.Measure.Range(MaterialProperty.CoatHeight).Map(static range => new Vector2(range.Least.X, range.Most.X)).IfNone(Vector2.Zero)
           from shown in when(complete, snapshot.Show(view.Mean, sample.First, sample.Spacing, active, heights, subject.Depth)).As()
           let translucent = view.Measure.Range(MaterialProperty.Transmission).Exists(static range => range.Most.W > 0f) || view.Measure.Range(MaterialProperty.GeometryOpacity).Exists(static range => range.Least.X < 1f)
           from sorted in unless(translucent == subject.Laid.Translucent,
               Stated(prior => prior.Map(held => held.Laid == subject.Laid ? held with { Laid = held.Laid with { Translucent = translucent } } : held))).As()
           select complete;
}
