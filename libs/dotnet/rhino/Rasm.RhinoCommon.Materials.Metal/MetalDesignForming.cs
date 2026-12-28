using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Forms designs on the graphics processor of a Mac, lights their pictures as a photographer does and draws a preview at the pixels a view shows")]
public sealed class MetalDesignForming(TimeProvider clock) : DesignForming {
    [Description("Time the first picture of a preview may take. It is as coarse as that asks, and gets finer behind the person")]
    public NodaTime.Duration Response { get; init; } = NodaTime.Duration.FromMilliseconds(50);

    public override IO<MaterialLibrary> Library(MaterialDesign design) => MetalMaterials.For(design).Map<MaterialLibrary>(static library => library);

    public override IO<MaterialLibrary> Open(Seq<string> shaderLibraries)
        => MetalMaterials.Default.Bind(standard => MetalMaterials.Open(standard.Device, shaderLibraries: shaderLibraries)).Map<MaterialLibrary>(static library => library);

    public override Option<IO<ISurfacePainter>> Painter(RhinoDoc document) => Some(MaterialPainter.Open(document, clock, Response));

    public override Option<IO<IRenderer>> Renderer => Some(MetalRenderer.Default.Map<IRenderer>(static renderer => renderer));

    // --- [PICTURES]

    public override IO<PixelFrame> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in MetalMaterials.For(design)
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

internal sealed class MaterialPainter : ISurfacePainter {
    [Description("Surfaces as the pass draws them, whatever design lies on them")]
    private sealed record Laying(Seq<ReachedSurface> Surfaces, HashMap<Guid, TexturePlacement> Mappings, TextureProjection Projection, UnitsNet.Length Width) {
        internal bool Translucent { get; init; }
    }

    private sealed record Subject(MaterialDesign Design, MaterialDomain.Tile Domain, Laying Laid);

    private sealed record Wanted(Option<Subject> Subject, HashMap<Guid, ulong> Views);

    private sealed record Former(TexturePool Textures, MaterialDomain.Tile Domain, MaterialSampler Sampler);

    private sealed record Sample(Rectangle Pixels, PixelExtent Extent, int Spacing, MaterialPoints Points);

    private sealed record Look(ShadingSnapshot Snapshot, Option<Sample> Seen);

    private sealed record Shown(ulong Generation, Subject Subject, int Spacing);

    private const int Lanes = 4;
    private const int MostMaps = 12;

    private static readonly Seq<int> s_spacings = [1, 2, 4];

    private static readonly FrozenSet<MaterialProperty> s_relief = [
        MaterialProperty.Height, MaterialProperty.CoatHeight, MaterialProperty.Slope, MaterialProperty.SlopeVariance, MaterialProperty.SlopeCovariance,
        MaterialProperty.CoatSlope, MaterialProperty.CoatSlopeVariance, MaterialProperty.CoatSlopeCovariance, MaterialProperty.SpreadSlope,
        MaterialProperty.Sky, MaterialProperty.Visibility, MaterialProperty.GlintDensity, MaterialProperty.GlintRoughness,
    ];

    private static readonly Seq<TextureLane> s_lit = material_texel.Properties
        .Filter(static property => (int)property * sizeof(float) < Unsafe.SizeOf<shading_surface_properties>() || s_relief.Contains(property)).Bind(MaterialPlane.Every).Strict();

    private readonly RhinoDoc _document;
    private readonly TimeProvider _clock;
    private readonly NodaTime.Duration _response;
    private readonly SurfaceShading _shading;
    private readonly Atom<Wanted> _wanted;
    private readonly Atom<HashMap<Guid, Shown>> _shown = Atom(HashMap<Guid, Shown>());
    private readonly Atom<Seq<TextureLane>> _varying = Atom(s_lit);
    private readonly Atom<Option<double>> _secondsPerPoint = Atom(Option<double>.None);
    private readonly Atom<Option<(Option<uint> Hash, float Gamma)>> _lit = Atom(Option<(Option<uint> Hash, float Gamma)>.None);
    private readonly Ref<Option<Owned<Former>>> _former = Ref(Option<Owned<Former>>.None);
    private readonly Ref<HashMap<Guid, Owned<Look>>> _looks = Ref(HashMap<Guid, Owned<Look>>());
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _finer = Ref(Option<Owned<ForkIO<Unit>>>.None);

    private MaterialPainter(RhinoDoc document, TimeProvider clock, NodaTime.Duration response, SurfaceShading shading, Atom<Wanted> wanted)
        => (_document, _clock, _response, _shading, _wanted) = (document, clock, response, shading, wanted);

    internal static IO<ISurfacePainter> Open(RhinoDoc document, TimeProvider clock, NodaTime.Duration response)
        => from wanted in atomIO(new Wanted(None, HashMap<Guid, ulong>()))
           from shading in SurfaceShading.Open(document, change => wanted.SwapIO(held => held with {
               Views = change.kind is rhino_shading_event_kind.closed ? held.Views.Remove(change.viewport) : held.Views.AddOrUpdate(change.viewport, change.generation),
           }).Map(static _ => unit))
           let painter = new MaterialPainter(document, clock, response, shading, wanted)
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
               })))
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
        => from shift in IO.lift(() => laid.Projection.Local(_document))
           let width = laid.Width.Meters.ToDouble()
           let placed = Transform.Translation(0d, width, 0d) * Transform.Diagonal(width, -width, 1d) * shift
           from mappings in toSeq(laid.Surfaces.Map(static row => row.Placed.Object).DistinctBy(static owner => owner.Id)).Strict().MapM(owner => Mapped(laid, owner).Map(mapping => (owner.Id, Mapping: mapping)))
           let mapped = mappings.ToFrozenDictionary(static row => row.Id, static row => row.Mapping)
           select laid.Surfaces.Map(row => new ShadedSurface(row, mapped[row.Placed.Object.Id], placed, laid.Translucent)).Strict();

    private static IO<TextureMapping> Mapped(Laying laid, RhinoObject owner)
        => laid.Mappings.Find(owner.Id).Map(static found => found.Mapping).Match(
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
        => work | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error, nameof(MaterialPainter))) >> Clear);

    private IO<Unit> Forgotten(HashMap<Guid, ulong> kept)
        => toSeq(_looks.Value.Keys).Filter(view => !kept.ContainsKey(view)).Strict().IterM(view => Scopes.Clear(_looks, view))
            >> _shown.SwapIO(held => held.Filter((view, _) => kept.ContainsKey(view))).Map(static _ => unit);

    private IO<Unit> Painted(Subject subject, HashMap<Guid, ulong> views)
        => from forgotten in Forgotten(views)
           from former in Formed(subject)
           from lit in MetalMaterials.For(subject.Design).Bind(Lit)
           from first in toSeq(views.AsIterable()).Filter(row => !_shown.Value.Find(row.Key).Exists(held => held.Generation == row.Value && held.Subject == subject)).Strict()
               .IterM(row => Present(Opened(former, row.Key, row.Value).Bind(look => Passed(former, subject, look))))
           from finer in Scopes.Replace(_finer, Scopes.Forked(Reported(Refined(former, subject, toSeq(views.Keys).Strict()))))
           select unit;

    private IO<Unit> Refined(Former former, Subject subject, Seq<Guid> views)
        => Seq(2, 1, 1).IterM(spacing => views.Filter(view => _shown.Value.Find(view).Exists(held => held.Subject == subject && held.Spacing > spacing)).Strict()
            .IterM(view => Present(Looked(former, view, Some(spacing)).Bind(look => Passed(former, subject, look)).Bracket())));

    private static IO<Unit> Present(IO<Unit> work) => work | @catch(static error => error.Only(RhinoReason.Missing), static _ => unitIO);

    private IO<Former> Formed(Subject subject)
        => _former.Value.Map(static held => held.Value).Filter(held => held.Domain == subject.Domain).Match(
            Some: held => unless(held.Sampler.Design == subject.Design, held.Sampler.Edit(subject.Design)).As().Map(_ => held),
            None: () => Scopes.Replace(_former,
                from library in MetalMaterials.For(subject.Design)
                from device in IO.lift(library.Device.ToFin(Fault.Of(RhinoReason.Unavailable, nameof(library.Device))))
                from renderer in use(MetalRenderer.For(device))
                from program in use(library.Compile(subject.Design))
                from sampler in use(program.Sampler(subject.Domain))
                select new Former(renderer.Textures, subject.Domain, sampler)));

    // --- [LIGHT]

    private IO<Unit> Lit(MetalMaterials library)
        => (from gamma in Lights.PreProcessGamma(_document)
            from environment in RenderSettingsSource.Read(_document, settings => IO.lift(() => Optional(_document.RenderEnvironments.Find(
                settings.RenderEnvironmentId(RenderSettings.EnvironmentUsage.Reflection, RenderSettings.EnvironmentPurpose.Standard))))).OnMainThread
            let shown = (environment.Map(static held => held.RenderHash), gamma)
            from stated in unless(_lit.Value == Some(shown),
                from around in environment.Traverse(held => Around(held, gamma).Bind(light => library.Scenes.Surroundings(new SceneLighting(light())))).As()
                from placed in _shading.Light(around)
                from kept in _lit.SwapIO(_ => Some(shown))
                select unit).As()
            select unit).Bracket();

    [Description("Reads an environment on Rhino's thread, and answers what turns it into light on any other while the scope is open")]
    internal static IO<Func<SceneSurroundings>> Around(RenderEnvironment environment, float gamma)
        => (from color in use(() => environment.SimulateEnvironment(isForDataOnly: true)).Map(static held => new Color4f(held.BackgroundColor))
            from texture in IO.lift(() => Optional(environment.FindChild(environment.TextureChildSlotName) as RenderTexture))
            from evaluator in texture.Traverse(static held => use(Calls.Of(() => held.CreateEvaluator(RenderTexture.TextureEvaluatorFlags.Normal)))).As()
            let read = from held in texture from sampled in evaluator select (Mode: held.GetInternalEnvironmentMappingMode(), Power: held.IsHdrCapable() ? 1f : gamma, Sampled: sampled)
            from extent in IO.lift(PixelExtent.Validated(1_024, 512))
            select fun(() => read.Match<SceneSurroundings>(
                Some: seen => new SceneSurroundings.Panorama(Picture.Of(new PixelFrame(System.Drawing.Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb),
                    pixels => Seen(pixels, extent, direction => RenderTexture.GetEnvironmentMappingProjection(seen.Mode, direction, out float u, out float v)
                        ? Light(seen.Sampled.GetColor(new Point3d(u, v, 0d), new Vector3d(1d / extent.Width, 0d, 0d), new Vector3d(0d, 1d / extent.Height, 0d)), seen.Power)
                        : Vector4.Zero)))),
                None: () => SceneSurroundings.Backdrop.Even(Light(color, gamma).AsVector3())))).OnMainThread;

    private static Vector4 Light(Color4f color, float power)
        => new(float.Pow(float.Max(color.R, 0f), power), float.Pow(float.Max(color.G, 0f), power), float.Pow(float.Max(color.B, 0f), power), 1f);

    private static void Seen(Span<float> pixels, PixelExtent extent, Func<Vector3d, Vector4> light) {
        for (int y = 0; y < extent.Height; y++)
            for (int x = 0; x < extent.Width; x++) {
                (double across, double up) = (((2 * x) + 1d) / extent.Width - 1d, 0.5d - (y + 0.5d) / extent.Height);
                light(new Vector3d(double.CosPi(across) * double.CosPi(up), -double.SinPi(across) * double.CosPi(up), double.SinPi(up))).CopyTo(pixels[(4 * (y * extent.Width + x))..]);
            }
    }

    // --- [VIEWS]

    private IO<Look> Opened(Former former, Guid view, ulong generation)
        => _looks.Value.Find(view).Map(static held => held.Value).Filter(held => held.Snapshot.Generation == generation)
            .Match(Some: IO.pure, None: () => Scopes.Replace(_looks, view, Looked(former, view, None)));

    private IO<Look> Looked(Former former, Guid view, Option<int> asked)
        => from snapshot in _shading.Snapshot(view)
           from seen in snapshot.Read()
           from sample in seen.Bind(pixels => Spacing(former.Textures, pixels, asked).Map(spacing => (Pixels: pixels, Spacing: spacing)))
               .Traverse(found => Sampled(former.Textures, snapshot, found.Pixels, found.Spacing)).As()
           select new Look(snapshot, sample);

    private Option<int> Spacing(TexturePool textures, Rectangle pixels, Option<int> asked) {
        double points = (double)pixels.Width * pixels.Height;
        double bytes = points * (3 + (_varying.Value.Count + Lanes - 1) / Lanes) * Lanes * Unsafe.SizeOf<Half>();
        int least = s_spacings.Find(spacing => bytes / (spacing * spacing) <= textures.Available / 4d).IfNone(s_spacings[^1]);
        return asked.Match(
            Some: spacing => Conversions.Present(spacing >= least, spacing),
            None: () => Some(int.Max(least, _secondsPerPoint.Value.Bind(rate => s_spacings.Find(spacing => rate * points / (spacing * spacing) <= _response.TotalSeconds)).IfNone(s_spacings[^1]))));
    }

    private static IO<Sample> Sampled(TexturePool textures, ShadingSnapshot snapshot, Rectangle pixels, int spacing)
        => from extent in IO.lift(PixelExtent.Validated((pixels.Width + spacing - 1) / spacing, (pixels.Height + spacing - 1) / spacing))
           from places in Leased(textures, extent, MTLPixelFormat.RGBA32Float)
           from steps in Leased(textures, extent, MTLPixelFormat.RGBA16Float)
           from read in snapshot.Read((pixels.Location, spacing, places.Texture, steps.Texture))
           select new Sample(pixels, extent, spacing, new MaterialPoints(new MetalTexture(places), new MetalTexture(steps)) { Spacing = spacing, Contents = (snapshot.Generation << 3) | (uint)spacing });

    private static IO<TextureLease> Leased(TexturePool textures, PixelExtent extent, MTLPixelFormat format)
        => use(IO.lift(() => textures.Leased(new TextureShape(extent, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))));

    // --- [PASSES]

    private IO<Unit> Passed(Former former, Subject subject, Look look)
        => look.Seen.Match(Some: sample => Finished(former, subject, look, sample).Bracket(), None: () => IO.pure(s_spacings[0]))
            .Bind(spacing => _shown.SwapIO(held => held.AddOrUpdate(look.Snapshot.Viewport, new Shown(look.Snapshot.Generation, subject, spacing)))).Map(static _ => unit);

    private IO<int> Finished(Former former, Subject subject, Look look, Sample sample)
        => from lanes in _varying.ValueIO
           from targets in toSeq(lanes.Chunk(Lanes)).Strict().MapM(four => Leased(former.Textures, sample.Extent, MTLPixelFormat.RGBA16Float).Map(lease => (Lanes: toSeq(four).Strict(), Lease: lease)))
           from started in IO.lift(_clock.GetTimestamp)
           from view in former.Sampler.Write(sample.Points with { Planes = targets.Map(static target => new MaterialPlane(new MetalTexture(target.Lease), target.Lanes)).Strict() })
           from rated in _secondsPerPoint.SwapIO(_ => Some(_clock.GetElapsedTime(started).TotalSeconds / ((double)sample.Extent.Width * sample.Extent.Height)))
           let varying = s_lit.Filter(lane => Varies(view.Measure, lane)).Take(MostMaps * Lanes).ToFrozenSet()
           from maps in IO.lift(() => targets.Filter(target => target.Lanes.Exists(varying.Contains)).Take(MostMaps)
               .Map(static target => (target.Lease.Detached(), Floats: target.Lanes.Map(static lane => (int)lane.Property + lane.Index).Strict())).Strict())
           from shown in look.Snapshot.Show(view.Mean, sample.Pixels.Location, sample.Spacing, maps)
           from kept in _varying.SwapIO(_ => s_lit.Filter(varying.Contains).Strict())
           let translucent = view.Measure.Range(MaterialProperty.Transmission).Exists(static range => range.Most.W > 0f) || view.Measure.Range(MaterialProperty.GeometryOpacity).Exists(static range => range.Least.X < 1f)
           from sorted in unless(translucent == subject.Laid.Translucent,
               Stated(prior => prior.Map(held => held.Laid == subject.Laid ? held with { Laid = held.Laid with { Translucent = translucent } } : held))).As()
           select varying.IsSubsetOf(lanes) ? sample.Spacing : 2 * sample.Spacing;

    private static bool Varies(MaterialMeasure measure, TextureLane lane)
        => measure.Range(lane.Property).Exists(range => range.Varies(lane.Index));
}
