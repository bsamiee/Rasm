using System.ComponentModel;
using Metal;
using Rasm.ClangSharp;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Metal.Commands;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Points of a material that the pixels of a view show")]
public sealed record MaterialPoints(
    [property: Description("RGBA32Float. Place in the material in meters, with coverage above 0 in alpha where a surface is seen")] IMTLTexture Places,
    [property: Description("RGBA16Float or RGBA32Float. Meters the place moves on the material's plane from one pixel to the next, toward the right in the first two lanes and down in the last")]
    IMTLTexture Steps) {
    [Description("R32Uint naming the surface of each point. Omit where all belong to the first object")]
    public Option<IMTLTexture> Slots { get; init; }

    [Description("Surfaces to form, each with relief of its own. Points of any other keep what their planes hold, so several samplers fill one picture. Omit for every covered point")]
    public Seq<(uint Slot, SurfaceIdentity Identity)> Objects { get; init; }

    [Description("Pixels from one point to the next")]
    public float Spacing { get; init; } = 1f;

    [Description("Number the caller changes with the points. The same number as in the last call leaves them as they were read, and 0 reads them anew")]
    public ulong Contents { get; init; }

    internal unsafe material_points Parameters(PinnedMemory pins) => new() {
        places = (void*)(nint)Places.Handle,
        steps = (void*)(nint)Steps.Handle,
        slots = MaterialSurroundings.Pointer(Slots),
        objects = pins.Of<material_sampled_object>(Objects.Map(static row => new material_sampled_object {
            slot = row.Slot, @object = row.Identity.Object, instance = row.Identity.Instance, face = row.Identity.Face,
        }).ToArray()),
        object_count = (nuint)Objects.Count,
        spacing = Spacing,
        contents = Contents,
    };
}

[Description("Step that looks across the whole surface, which no point forms by itself, and what the planes show of it")]
public sealed record PreparedStep(
    [property: Description("Stage of the design, and none for a measure of its surroundings")] Option<MaterialStep> Step,
    material_preparation Preparation,
    [property: Description("Pitch it was found at, once it was")] Option<UnitsNet.Length> Pitch);

[Description("What a view shows: the range of every property over the points formed, and their mean, by which a caller sets its exposure or a flat stand-in")]
public sealed record MaterialView(MaterialMeasure Measure, material_texel Mean);

[Description("A material laid on a surface and formed where a view looks. Relief, sky and weather are prepared once and kept while the view moves and the design is edited")]
public sealed unsafe class MaterialSampler : IDisposable {
    private readonly MaterialSession _session;

    [Description("The design as it is formed now")]
    public MaterialDesign Design => _session.Program.Design;

    [Description("What belongs to the surface alone, as it is formed now")]
    public MaterialInstance Instance => _session.Instance;

    private MaterialSampler(MaterialSession session) => _session = session;

    internal static IO<MaterialSampler> Of(MaterialProgram program, MaterialDomain.Tile domain, ulong memory, WorkPace pace)
        => IO.lift(() => {
            material_domain planned = domain.Parameters(program.Domain);
            return MaterialSession.Of(program, domain, (form, instance, error) => {
                using PinnedMemory pins = new();
                material_domain over = planned;
                material_environment around = domain.Surroundings.Parameters(pins);
                material_sampler* made = null;
                material_status status = MetalMaterials.Interface->sampler_create(form, instance, &over, &around, memory, pace.Parameters, &made, error);
                GC.KeepAlive(domain);
                return (status, (nint)made);
            }, static address => MetalMaterials.Interface->sampler_destroy((material_sampler*)address)).Map(static session => new MaterialSampler(session));
        });

    [Description("Stops what is running and lets go of what was prepared")]
    public void Dispose() => _session.Dispose();

    // --- [EDITING]

    [Description("Goes on with an edited design, with surroundings measured in the meantime, or with strokes or walls of the surface's own. What was prepared before the first change stays")]
    public IO<Unit> Edit(MaterialDesign design, Option<MaterialSurroundings> surroundings = default, Option<MaterialInstance> instance = default)
        => _session.InTurn(Edited(design, surroundings, instance)).Map(static _ => unit);

    private IO<bool> Edited(MaterialDesign design, Option<MaterialSurroundings> surroundings, Option<MaterialInstance> instance)
        => _session.Edited(design, instance, (address, program, owner, error) => {
            using PinnedMemory pins = new();
            material_environment* around = (material_environment*)surroundings.Map(stated => (nint)pins.Of<material_environment>(new[] { stated.Parameters(pins) })).IfNone(0);
            material_status status = MetalMaterials.Interface->sampler_edit((material_sampler*)address, program, owner, around, error);
            GC.KeepAlive(surroundings);
            return status;
        }, always: surroundings.IsSome);

    // --- [FORMING]

    [Description("Forms the points, and first what lies around them. One that was stopped goes on when the same is asked for again")]
    public IO<MaterialView> Write(MaterialPoints points, Seq<MaterialPlane> planes, Option<(IMTLTexture Texture, ulong Mask)> rows = default, Option<IProgress<double>> progress = default)
        => _session.InTurn(Written(points, planes, rows, progress));

    [Description("""
        Forms a design at the points of a view, or answers none where a newer design or a newer view was asked for while this one waited.
        The one being formed always finishes, so a control or a camera that keeps moving keeps showing
        """)]
    public IO<Option<MaterialView>> Follow(
        MaterialDesign design, MaterialPoints points, Seq<MaterialPlane> planes, Option<(IMTLTexture Texture, ulong Mask)> rows = default, Option<MaterialInstance> instance = default)
        => _session.Newest(Edited(design, None, instance).Bind(_ => Written(points, planes, rows, None)));

    [Description("Forms so many parts more, a part taking about one command of the pace. None until every point is formed")]
    public IO<Option<MaterialView>> Advance(uint parts, MaterialPoints points, Seq<MaterialPlane> planes, Option<(IMTLTexture Texture, ulong Mask)> rows = default)
        => _session.InTurn(Writing(points, planes, rows, uint.Max(1u, parts), None));

    private IO<MaterialView> Written(MaterialPoints points, Seq<MaterialPlane> planes, Option<(IMTLTexture Texture, ulong Mask)> rows, Option<IProgress<double>> progress)
        => Writing(points, planes, rows, 0u, progress).Bind(static view => IO.lift(view.ToFin(Errors.Cancelled)));

    private IO<Option<MaterialView>> Writing(MaterialPoints points, Seq<MaterialPlane> planes, Option<(IMTLTexture Texture, ulong Mask)> rows, uint parts, Option<IProgress<double>> progress)
        => _session.Watched((address, cancelled, share, error) => {
            using PinnedMemory pins = new();
            material_points stated = points.Parameters(pins);
            material_plane* first = pins.Of<material_plane>(planes.Map(plane => plane.Parameters(pins)).ToArray());
            material_measure measure;
            material_texel mean;
            material_status status = MetalMaterials.Interface->sampler_write((material_sampler*)address, &stated, first, (nuint)planes.Count,
                MaterialSurroundings.Pointer(rows.Map(static held => held.Texture)), rows.Map(static held => held.Mask).IfNone(0ul), parts, cancelled, share, &measure, &mean, error);
            GC.KeepAlive((points, planes, rows));
            return (status, *share < 1d ? Option<(material_measure Measure, material_texel Mean)>.None : Some((measure, mean)));
        }, points, progress).Map(static found => found.Map(static held => new MaterialView(new MaterialMeasure(held.Measure, MaterialMeasure.Stored), held.Mean)));

    [Description("Steps that look across the whole surface, and what the planes show of each")]
    public IO<Seq<PreparedStep>> Prepared
        => _session.InTurn(IO.lift(() => _session.Read(address => {
            material_sampled_stage* first = null;
            nuint count = MetalMaterials.Interface->sampler_stages_read((material_sampler*)address, &first);
            Seq<MaterialStep> steps = Design.Steps;
            return toSeq(new ReadOnlySpan<material_sampled_stage>(first, checked((int)count)).ToArray()).Map(row => new PreparedStep(
                row.node < (uint)steps.Count ? Some(steps[(int)row.node]) : None, row.preparation, row.pitch > 0f ? Some(UnitsNet.Length.FromMeters(row.pitch)) : None)).Strict();
        })));
}
