using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialPainter : ISurfacePainter {
    private sealed record Subject(MaterialDesign Design, MaterialDomain.Tile Domain, TextureProjection Projection, LaidSurfaces Surfaces) {
        internal bool Translucent { get; init; }

        internal (LaidSurfaces Surfaces, TextureProjection Projection, Option<UnitsNet.Length> Width, bool Translucent) Laid => (Surfaces, Projection, Domain.Width, Translucent);
    }

    private sealed record Wanted(Option<Subject> Subject, HashMap<Guid, ulong> Views);

    private sealed record Former(TexturePool Textures, MaterialDomain.Tile Domain, MaterialSampler Sampler);

    private sealed record Sample(Rectangle Pixels, PixelExtent Extent, int Spacing, MaterialPoints Points);

    private sealed record Look(ShadingLease Lease, Seq<uint> Slots, Option<Sample> Seen);

    private sealed record Shown(ulong Generation, Subject Subject, int Spacing);

    private const int Lanes = 4;
    private const int MostMaps = 12;

    private static readonly Seq<int> s_spacings = [1, 2, 4];

    private static readonly FrozenSet<material_property> s_relief = [
        material_property.height, material_property.coat_height, material_property.slope, material_property.slope_variance, material_property.slope_covariance,
        material_property.coat_slope, material_property.coat_slope_variance, material_property.coat_slope_covariance, material_property.spread_slope,
        material_property.sky, material_property.visibility, material_property.glint_density, material_property.glint_roughness,
    ];

    private static readonly Seq<TextureLane> s_lit = material_texel.Stored
        .Filter(static channel => (int)channel.Property * sizeof(float) < Unsafe.SizeOf<metal_surface_properties>() || s_relief.Contains(channel.Property))
        .Bind(static channel => MaterialPlane.Every(channel.Property)).Strict();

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

    public static IO<ISurfacePainter> Open(RhinoDoc document, TimeProvider clock, Option<NodaTime.Duration> response = default)
        => from wanted in atomIO(new Wanted(None, HashMap<Guid, ulong>()))
           from shading in SurfaceShading.Open(document, change => wanted.SwapIO(held => held with {
               Views = change.kind is rhino_shading_event_kind.closed ? held.Views.Remove(change.viewport) : held.Views.AddOrUpdate(change.viewport, change.generation),
           }).Map(static _ => unit))
           let painter = new MaterialPainter(document, clock, response.IfNone(static () => NodaTime.Duration.FromMilliseconds(50)), shading, wanted)
           from asked in HostEvent.Of(wanted).OpenFeed(new BoundedChannelOptions(1) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest })
           from working in Scopes.Forked(asked.ReduceIO(unit, (_, next) => painter.Followed(next).Map(static _ => Reduced.Continue(unit))))
           select (ISurfacePainter)painter;

    // --- [SURFACES]

    public IO<Seq<ReachedSurface>> Paint(MaterialAppearance appearance, LaidSurfaces surfaces)
        => appearance is MaterialFinish finish
            ? (from design in DesignMaterial.Resolve(finish.Design, _document)
               from extent in IO.lift(PixelExtent.Validated(finish.Texels, finish.Texels))
               from stated in Stated(prior => Some(new Subject(design, MaterialForming.Repeat(finish, extent), finish.Projected(finish.Formed), surfaces) { Translucent = prior.Exists(static held => held.Translucent) }))
               select surfaces.Rows.Filter(static row => !IsDrawn(row)).Strict())
            : Clear.Map(_ => surfaces.Rows);

    public IO<Unit> Clear => Stated(static _ => None);

    private static bool IsDrawn(ReachedSurface row) => row.Faces.IsEmpty || row.Placed.Object.ObjectType is not ObjectType.Extrusion;

    private IO<Unit> Stated(Func<Option<Subject>, Option<Subject>> change)
        => (from prior in IO.lift(() => _wanted.Value.Subject)
            let next = change(prior)
            from laid in unless(prior.Map(static held => held.Laid) == next.Map(static held => held.Laid),
                next.Match(Some: Shaded, None: static () => IO.pure(Seq<ShadedSurface>())).Bind(_shading.Set).Bracket()).As()
            from stated in _wanted.SwapIO(held => held with { Subject = next })
            select unit).OnMainThread;

    private IO<Seq<ShadedSurface>> Shaded(Subject subject)
        => from shift in IO.lift(() => Shift(subject.Projection))
           from boxed in subject.Projection is TextureProjection.Mapped ? IO.pure(Option<TextureMapping>.None) : TexturePlacement.WorldBox().Map(static made => Some(made))
           let width = subject.Domain.Width.IfNone(subject.Design.Width).Meters.ToDouble()
           let placed = Transform.Translation(0d, width, 0d) * Transform.Diagonal(width, -width, 1d) * shift
           from rows in subject.Surfaces.Rows.Filter(IsDrawn).Strict().MapM(row => Mapped(subject, row, boxed).Map(mapping => new ShadedSurface(row, mapping, placed, subject.Translucent)))
           select rows;

    private Transform Shift(TextureProjection projection) {
        LengthUnit units = _document.ModelUnits;
        using SimulatedTexture placement = new(_document);
        projection.Place(placement, LengthUnit.Scale(in units, in LengthUnit.Meters));
        using Texture picture = placement.Texture();
        return picture.UvwTransform;
    }

    private static IO<TextureMapping> Mapped(Subject subject, ReachedSurface row, Option<TextureMapping> boxed)
        => (subject.Surfaces.Mappings.Find(row.Placed.Object.Id).Map(static laid => laid.Mapping) || boxed).Match(
            Some: IO.pure,
            None: () => TexturePlacement.Read(row.Placed.Object)
                .Bind(held => held.Find(placed => subject.Projection is TextureProjection.Mapped { Channel: var channel } && placed.Channel == channel).Match(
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
        => +(work | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error, nameof(MaterialPainter))) >> Clear));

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

    private static IO<Unit> Present(IO<Unit> work) => +(work | @catch(static error => error.Only(RhinoReason.Missing), static _ => unitIO));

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
        => (from gamma in MaterialBake.Decoding(Some(_document))
            from environment in RenderSettingsSource.Read(_document, settings => IO.lift(() => Optional(_document.RenderEnvironments.Find(
                settings.RenderEnvironmentId(RenderSettings.EnvironmentUsage.Reflection, RenderSettings.EnvironmentPurpose.Standard))))).OnMainThread
            let shown = (environment.Map(static held => held.RenderHash), gamma)
            from stated in unless(_lit.Value == Some(shown),
                from around in environment.Traverse(held => Around(held, gamma).Bind(surroundings => library.Scenes.Surroundings(new SceneLighting(surroundings)))).As()
                from placed in _shading.Light(around)
                from kept in _lit.SwapIO(_ => Some(shown))
                select unit).As()
            select unit).Bracket();

    private static IO<SceneSurroundings> Around(RenderEnvironment environment, float gamma)
        => from color in use(() => environment.SimulateEnvironment(isForDataOnly: true)).Map(static held => new Color4f(held.BackgroundColor)).OnMainThread
           from texture in IO.lift(() => Optional(environment.FindChild(environment.TextureChildSlotName) as RenderTexture)).OnMainThread
           from evaluator in texture.Traverse(static held => use(Calls.Of(() => held.CreateEvaluator(RenderTexture.TextureEvaluatorFlags.Normal)))).As().OnMainThread
           from extent in IO.lift(PixelExtent.Validated(1_024, 512))
           select (from held in texture from sampled in evaluator select (Mode: held.GetInternalEnvironmentMappingMode(), Power: held.IsHdrCapable() ? 1f : gamma, Sampled: sampled)).Match<SceneSurroundings>(
               Some: read => new SceneSurroundings.Panorama(new PixelFrame(System.Drawing.Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorMetadata.LinearSrgb.Encoding),
                   pixels => Seen(pixels, extent, direction => RenderTexture.GetEnvironmentMappingProjection(read.Mode, direction, out float u, out float v)
                       ? Light(read.Sampled.GetColor(new Point3d(u, v, 0d), new Vector3d(1d / extent.Width, 0d, 0d), new Vector3d(0d, 1d / extent.Height, 0d)), read.Power)
                       : Vector4.Zero))) { Turn = Quaternion.CreateFromAxisAngle(Vector3.UnitX, -float.Pi / 2f) },
               None: () => SceneSurroundings.Backdrop.Even(Light(color, gamma).AsVector3()));

    private static Vector4 Light(Color4f color, float power)
        => new(float.Pow(float.Max(color.R, 0f), power), float.Pow(float.Max(color.G, 0f), power), float.Pow(float.Max(color.B, 0f), power), 1f);

    private static void Seen(Span<float> pixels, PixelExtent extent, Func<Vector3d, Vector4> light) {
        for (int y = 0; y < extent.Height; y++)
            for (int x = 0; x < extent.Width; x++) {
                (double across, double up) = (((2 * x) + 1d) / extent.Width - 1d, 0.5d - (y + 0.5d) / extent.Height);
                light(new Vector3d(double.SinPi(across) * double.CosPi(up), double.CosPi(across) * double.CosPi(up), double.SinPi(up))).CopyTo(pixels[(4 * (y * extent.Width + x))..]);
            }
    }

    // --- [VIEWS]

    private IO<Look> Opened(Former former, Guid view, ulong generation)
        => _looks.Value.Find(view).Map(static held => held.Value).Filter(held => held.Lease.Generation == generation)
            .Match(Some: IO.pure, None: () => Scopes.Replace(_looks, view, Looked(former, view, None)));

    private IO<Look> Looked(Former former, Guid view, Option<int> asked)
        => from lease in _shading.Lease(view)
           from areas in lease.Areas
           let slots = areas.Filter(static area => area.status is rhino_status.done or rhino_status.declined).Map(static area => area.slot).Strict()
           let seen = areas.Filter(static area => area.visible_pixels > 0u).Map(static area => new Rectangle((int)area.first_pixel_x, (int)area.first_pixel_y, (int)area.pixel_width, (int)area.pixel_height)).Strict()
           from sample in seen.Head.Map(first => seen.Tail.Fold(first, static (whole, area) => Rectangle.Union(whole, area)))
               .Bind(pixels => Spacing(former.Textures, pixels, asked).Map(spacing => (Pixels: pixels, Spacing: spacing)))
               .Traverse(found => Sampled(former.Textures, lease, found.Pixels, found.Spacing)).As()
           select new Look(lease, slots, sample);

    private Option<int> Spacing(TexturePool textures, Rectangle pixels, Option<int> asked) {
        double points = (double)pixels.Width * pixels.Height;
        double bytes = points * (3 + (_varying.Value.Count + Lanes - 1) / Lanes) * Lanes * Unsafe.SizeOf<Half>();
        int least = s_spacings.Find(spacing => bytes / (spacing * spacing) <= textures.Available / 4d).IfNone(s_spacings[^1]);
        return asked.Match(
            Some: spacing => Conversions.Present(spacing >= least, spacing),
            None: () => Some(int.Max(least, _secondsPerPoint.Value.Bind(rate => s_spacings.Find(spacing => rate * points / (spacing * spacing) <= _response.TotalSeconds)).IfNone(s_spacings[^1]))));
    }

    private static IO<Sample> Sampled(TexturePool textures, ShadingLease lease, Rectangle pixels, int spacing)
        => from extent in IO.lift(PixelExtent.Validated((pixels.Width + spacing - 1) / spacing, (pixels.Height + spacing - 1) / spacing))
           from places in Leased(textures, extent, MTLPixelFormat.RGBA32Float)
           from steps in Leased(textures, extent, MTLPixelFormat.RGBA16Float)
           from read in lease.Read(pixels.Location, spacing, places.Texture, steps.Texture)
           select new Sample(pixels, extent, spacing, new MaterialPoints(places.Texture, steps.Texture) { Spacing = spacing, Contents = (lease.Generation << 3) | (uint)spacing });

    private static IO<TextureLease> Leased(TexturePool textures, PixelExtent extent, MTLPixelFormat format)
        => use(IO.lift(() => textures.Leased(new TextureShape(extent, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))));

    // --- [PASSES]

    private IO<Unit> Passed(Former former, Subject subject, Look look)
        => look.Seen.Match(Some: sample => Finished(former, subject, look, sample).Bracket(), None: () => IO.pure(s_spacings[0]))
            .Bind(spacing => _shown.SwapIO(held => held.AddOrUpdate(look.Lease.Viewport, new Shown(look.Lease.Generation, subject, spacing)))).Map(static _ => unit);

    private IO<int> Finished(Former former, Subject subject, Look look, Sample sample)
        => from lanes in _varying.ValueIO
           from targets in toSeq(lanes.Chunk(Lanes)).Strict().MapM(four => Leased(former.Textures, sample.Extent, MTLPixelFormat.RGBA16Float).Map(lease => (Lanes: toSeq(four).Strict(), Lease: lease)))
           from started in IO.lift(_clock.GetTimestamp)
           from view in former.Sampler.Write(sample.Points, targets.Map(static target => new MaterialPlane(target.Lease.Texture, target.Lanes)).Strict())
           from rated in _secondsPerPoint.SwapIO(_ => Some(_clock.GetElapsedTime(started).TotalSeconds / ((double)sample.Extent.Width * sample.Extent.Height)))
           let varying = s_lit.Filter(lane => Varies(view.Measure, lane)).Take(MostMaps * Lanes).ToFrozenSet()
           from maps in IO.lift(() => targets.Filter(target => target.Lanes.Exists(varying.Contains)).Take(MostMaps)
               .Map(static target => (target.Lease.Detached(), Floats: target.Lanes.Map(static lane => (int)lane.Channel.Property + lane.Index).Strict())).Strict())
           from shown in look.Lease.Finish(look.Slots, view.Mean, sample.Pixels.Location, sample.Spacing, maps)
           from kept in _varying.SwapIO(_ => s_lit.Filter(varying.Contains).Strict())
           let translucent = view.Measure.Most.Values(material_property.transmission).W > 0f || view.Measure.Least.Values(material_property.geometry_opacity).X < 1f
           from sorted in unless(translucent == subject.Translucent,
               Stated(prior => prior.Map(held => ReferenceEquals(held.Surfaces, subject.Surfaces) ? held with { Translucent = translucent } : held))).As()
           select varying.IsSubsetOf(lanes) ? sample.Spacing : 2 * sample.Spacing;

    private static bool Varies(MaterialMeasure measure, TextureLane lane)
        => measure.Least.Values(lane.Channel.Property)[lane.Index] != measure.Most.Values(lane.Channel.Property)[lane.Index];
}
