using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialPoints(
    SurfaceTexture Places,
    SurfaceTexture Steps) {
    public Seq<MaterialPlane> Planes { get; init; }

    public Option<(SurfaceTexture Texture, ulong Mask)> Rows { get; init; }

    public Option<SurfaceTexture> Slots { get; init; }

    public Seq<(uint Slot, SurfaceIdentity Identity)> Objects { get; init; }

    public float Spacing { get; init; } = 1f;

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

public sealed record PreparedStep(
    Option<MaterialStep> Step,
    bool Omitted,
    Option<UnitsNet.Length> Pitch);

public sealed record MaterialView(MaterialMeasure Measure, material_texel Mean);

public sealed unsafe class MaterialSampler : IDisposable {
    private readonly MaterialSession _session;

    public MaterialDesign Design => _session.Program.Design;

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

    public void Dispose() => _session.Dispose();

    // --- [EDITING]

    public IO<Unit> Edit(MaterialDesign design, Option<MaterialSurroundings> surroundings = default, Option<MaterialInstance> instance = default)
        => _session.InTurn(Edited(design, surroundings, instance)).Map(static _ => unit);

    private IO<bool> Edited(MaterialDesign design, Option<MaterialSurroundings> surroundings, Option<MaterialInstance> instance)
        => _session.Edited(design, instance, (address, program, owner, error) => {
            using PinnedMemory pins = new();
            material_environment* around = (material_environment*)surroundings.Map(stated => (nint)pins.Of<material_environment>(new[] { stated.Parameters(_session.Library, pins) })).IfNone(0);
            return _session.Library.Table->sampler_edit((material_sampler*)address, program, owner, around, error);
        }, surroundings);

    // --- [FORMING]

    public IO<MaterialView> Write(MaterialPoints points, Option<IProgress<double>> progress = default) => _session.InTurn(Written(points, progress));

    public IO<Option<MaterialView>> Follow(MaterialDesign design, MaterialPoints points, Option<MaterialInstance> instance = default)
        => _session.Newest(Edited(design, None, instance).Bind(_ => Written(points, None)));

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
            scheduling_status status = _session.Library.Table->sampler_write((material_sampler*)address, &stated, planes, (nuint)points.Planes.Count,
                _session.Library.Address(points.Rows.Map(static rows => rows.Texture), pins), points.Rows.Map(static rows => rows.Mask).IfNone(0ul), parts, cancelled, share, &measure, &mean, error);
            GC.KeepAlive(points);
            return (status, *share < 1d ? Option<(material_measure Measure, material_texel Mean)>.None : Some((Measure: measure, Mean: mean)));
        }, points, progress, points.Textures).Map(static found => found.Map(static held => new MaterialView(new MaterialMeasure(held.Measure, material_texel.Properties), held.Mean)));

    public IO<Seq<PreparedStep>> Prepared
        => _session.InTurn(IO.lift(() => _session.Read(address => {
            material_sampled_stage* first = null;
            nuint count = _session.Library.Table->sampler_stages_read((material_sampler*)address, &first);
            Seq<MaterialStep> steps = Design.Steps;
            return toSeq(new ReadOnlySpan<material_sampled_stage>(first, checked((int)count)).ToArray()).Map(row => new PreparedStep(
                row.node < steps.Count ? Some(steps[(int)row.node]) : None, row.preparation is material_preparation.omitted, row.pitch > 0f ? Some(UnitsNet.Length.FromMeters(row.pitch)) : None)).Strict();
        })));
}
