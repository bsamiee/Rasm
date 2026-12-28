using System.ComponentModel;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Points of a material that the pixels of a view show, and the textures that take them")]
public sealed record MaterialPoints(
    [property: Description("Four lanes of 32-bit floats. Place in the material in meters, with coverage above 0 in alpha where a surface is seen")] SurfaceTexture Places,
    [property: Description("Four lanes of 16-bit or 32-bit floats. Meters the place moves on the material's plane from one pixel to the next, toward the right in the first two lanes and down in the last")]
    SurfaceTexture Steps) {
    [Description("Each the size of the points. Directions run along the right and down of the material, not of the view")]
    public Seq<MaterialPlane> Planes { get; init; }

    [Description("Array texture that takes whole rows of the surface record, one slice for each bit of the mask")]
    public Option<(SurfaceTexture Texture, ulong Mask)> Rows { get; init; }

    [Description("One lane of 32-bit whole numbers naming the surface of each point. Omit where all belong to the first object")]
    public Option<SurfaceTexture> Slots { get; init; }

    [Description("Surfaces to form, each with relief of its own. Points of any other keep what their planes hold, so several samplers fill one picture. Omit for every covered point")]
    public Seq<(uint Slot, SurfaceIdentity Identity)> Objects { get; init; }

    [Description("Pixels from one point to the next")]
    public float Spacing { get; init; } = 1f;

    [Description("Number the caller changes with the points. The same number as in the last call leaves them as they were read, and 0 reads them anew")]
    public ulong Contents { get; init; }

    internal Seq<SurfaceTexture> Textures
        => Seq(Places, Steps) + Slots.ToSeq() + Planes.Map(static plane => plane.Texture) + Rows.Map(static rows => rows.Texture).ToSeq();

    internal unsafe material_points Parameters(MaterialLibrary library, PinnedMemory pins) => new() {
        places = library.Address(Places, pins),
        steps = library.Address(Steps, pins),
        slots = library.Address(Slots, pins),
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
    [property: Description("Left out, so the surface before it shows. Any other was found once over the whole surface, at a pitch that can be coarser than the points")] bool Omitted,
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
            material_interface* table = program.Library.Table;
            return MaterialSession.Of(program, domain, (form, instance, over, around, error) => {
                material_sampler* made = null;
                return (table->sampler_create(form, instance, over, around, memory, pace.Parameters, &made, error), (nint)made);
            }, address => table->sampler_destroy((material_sampler*)address)).Map(static planned => new MaterialSampler(planned.Session));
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
            material_environment* around = (material_environment*)surroundings.Map(stated => (nint)pins.Of<material_environment>(new[] { stated.Parameters(_session.Library, pins) })).IfNone(0);
            return _session.Library.Table->sampler_edit((material_sampler*)address, program, owner, around, error);
        }, surroundings);

    // --- [FORMING]

    [Description("Forms the points, and first what lies around them. One that was stopped goes on when the same is asked for again")]
    public IO<MaterialView> Write(MaterialPoints points, Option<IProgress<double>> progress = default) => _session.InTurn(Written(points, progress));

    [Description("""
        Forms a design at the points of a view, or answers none where a newer design or a newer view was asked for while this one waited.
        The one being formed always finishes, so a control or a camera that keeps moving keeps showing
        """)]
    public IO<Option<MaterialView>> Follow(MaterialDesign design, MaterialPoints points, Option<MaterialInstance> instance = default)
        => _session.Newest(Edited(design, None, instance).Bind(_ => Written(points, None)));

    [Description("Forms so many parts more, a part taking about one command of the pace. None until every point is formed")]
    public IO<Option<MaterialView>> Advance(uint parts, MaterialPoints points) => _session.InTurn(Writing(points, uint.Max(1u, parts), None));

    private IO<MaterialView> Written(MaterialPoints points, Option<IProgress<double>> progress)
        => Writing(points, 0u, progress).Bind(static view => IO.lift(view.ToFin(Errors.Cancelled)));

    private IO<Option<MaterialView>> Writing(MaterialPoints points, uint parts, Option<IProgress<double>> progress)
        => _session.Watched((address, cancelled, share, error) => {
            using PinnedMemory pins = new();
            material_points stated = points.Parameters(_session.Library, pins);
            material_plane* planes = pins.Of<material_plane>(points.Planes.Map(plane => plane.Parameters(_session.Library, pins)).ToArray());
            material_measure measure;
            material_texel mean;
            material_status status = _session.Library.Table->sampler_write((material_sampler*)address, &stated, planes, (nuint)points.Planes.Count,
                _session.Library.Address(points.Rows.Map(static rows => rows.Texture), pins), points.Rows.Map(static rows => rows.Mask).IfNone(0ul), parts, cancelled, share, &measure, &mean, error);
            GC.KeepAlive(points);
            return (status, *share < 1d ? Option<(material_measure Measure, material_texel Mean)>.None : Some((Measure: measure, Mean: mean)));
        }, points, progress, points.Textures).Map(static found => found.Map(static held => new MaterialView(new MaterialMeasure(held.Measure, material_texel.Properties), held.Mean)));

    [Description("Steps that look across the whole surface, and what the planes show of each")]
    public IO<Seq<PreparedStep>> Prepared
        => _session.InTurn(IO.lift(() => _session.Read(address => {
            material_sampled_stage* first = null;
            nuint count = _session.Library.Table->sampler_stages_read((material_sampler*)address, &first);
            Seq<MaterialStep> steps = Design.Steps;
            return toSeq(new ReadOnlySpan<material_sampled_stage>(first, checked((int)count)).ToArray()).Map(row => new PreparedStep(
                row.node < (uint)steps.Count ? Some(steps[(int)row.node]) : None, row.preparation is material_preparation.omitted, row.pitch > 0f ? Some(UnitsNet.Length.FromMeters(row.pitch)) : None)).Strict();
        })));
}
