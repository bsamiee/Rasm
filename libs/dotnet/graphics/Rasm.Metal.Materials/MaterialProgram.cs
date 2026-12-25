using System.Buffers;
using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance.Helpers;
using Metal;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MaterialPlane(material_property Property, IMTLTexture Texture, float Least = 0f, float Most = 0f);

public sealed record MaterialBaking(material_domain Domain) {
    public material_environment Environment { get; init; }
    public Seq<MaterialPlane> Planes { get; init; }
    public Option<(IMTLTexture Texture, uint Mask)> Rows { get; init; }
    public Option<IMTLTexture> Positions { get; init; }
    public Option<IMTLTexture> Charts { get; init; }
    public Option<IMTLTexture> Sky { get; init; }
    public Option<IMTLTexture> Curvature { get; init; }
    public Option<IMTLTexture> Ground { get; init; }
    public Option<IMTLTexture> Runoff { get; init; }
    public Option<IMTLTexture> Regions { get; init; }
    public Option<IMTLTexture> Hardness { get; init; }
    public Option<IMTLTexture> Supply { get; init; }
    public Option<Relief_weathering> Weathering { get; init; }
    public GpuPace Pace { get; init; } = GpuPace.Default;
}

public sealed unsafe class MaterialProgram : SafeHandleZeroOrMinusOneIsInvalid {
    private readonly struct Padded(nint pixels, nint donors) : IAction {
        public void Invoke(int i) {
            uint donor = ((uint*)donors)[i];
            ((Vector4*)pixels)[i] = ((Vector4*)pixels)[donor is uint.MaxValue ? i : (int)donor];
        }
    }

    private readonly MaterialLibrary _library;
    private readonly Seq<TextureLease> _images;

    private MaterialProgram(material_program* program, MaterialLibrary library, Seq<TextureLease> images) : base(ownsHandle: true) {
        SetHandle((nint)program);
        bool held = false;
        library.DangerousAddRef(ref held);
        (_library, _images) = (library, images);
    }

    protected override bool ReleaseHandle() {
        NativeMethods.material_program_destroy((material_program*)handle);
        _library.DangerousRelease();
        _ = _images.Iter(static image => image.Dispose());
        return true;
    }

    // --- [COMPILATION]

    public static IO<MaterialProgram> Compiled(MaterialLibrary library, TexturePool textures, MaterialSurface surface, Option<MaterialSurface> formed = default)
        => IO.lift(() => {
            Seq<TextureLease> images = [];
            Seq<MaterialSurface> surfaces = surface.Ordered;
            return Try.lift(() => surfaces.Bind(static node => node.Varying).Choose(static control => control.Image)
                    .Traverse(image => textures.Leased(image).Map(lease => images = images.Add(lease))).As()
                    .Bind(_ => Created(library, surfaces, formed, images))).Run()
                .MapFail(error => {
                    _ = images.Iter(static image => image.Dispose());
                    return error;
                });
        });

    private static Fin<MaterialProgram> Created(MaterialLibrary library, Seq<MaterialSurface> surfaces, Option<MaterialSurface> formed, Seq<TextureLease> images)
        => from layouts in surfaces.Traverse(surface => library.Layout(surface.Stage)).As()
           from relief in formed.Traverse(surface => Numbered(surfaces, surface).ToFin(Fault.Of(ImagingReason.Missing, surface.Stage))).As()
           from created in Created(library, surfaces, layouts, relief.IfNone(0u), images)
           select created;

    private static Option<uint> Numbered(Seq<MaterialSurface> surfaces, MaterialSurface surface)
        => surfaces.Map(static (held, index) => (Held: held, Number: (uint)index + 1u)).Find(row => ReferenceEquals(row.Held, surface)).Map(static row => row.Number);

    private static Fin<MaterialProgram> Created(
        MaterialLibrary library, Seq<MaterialSurface> surfaces, Seq<FrozenDictionary<uint, material_parameter>> layouts, uint formed, Seq<TextureLease> images) {
        List<MemoryHandle> pins = [];
        material_node[] nodes = new material_node[surfaces.Count];
        Seq<TextureLease> pending = images;
        try {
            foreach ((MaterialSurface surface, FrozenDictionary<uint, material_parameter> layout, int index) in surfaces
                .Zip(layouts, static (surface, layout) => (Surface: surface, Layout: layout)).Map(static (row, index) => (row.Surface, row.Layout, index))) {
                material_varying[] varying = new material_varying[surface.Varying.Count];
                foreach (((material_varying control, Option<PixelFrame> image), int row) in surface.Varying.Map(static (held, row) => (held, row))) {
                    varying[row] = layout.TryGetValue(control.offset, out material_parameter parameter)
                        ? control with { lanes = parameter.lanes, scalar = parameter.scalar } : control;
                    varying[row].field.image = image.IsSome ? (void*)(nint)pending[0].Texture.Handle : null;
                    pending = image.IsSome ? pending.Tail : pending;
                }
                nodes[index] = new material_node {
                    stage = (sbyte*)Pinned(pins, Encoding.UTF8.GetBytes($"{surface.Stage.Name}\0")),
                    record = Pinned(pins, ImmutableCollectionsMarshal.AsArray(surface.Controls)!),
                    size = (nuint)surface.Controls.Length,
                    varying = (material_varying*)Pinned(pins, varying),
                    varying_count = (nuint)varying.Length,
                    before = surface.Before.Bind(held => Numbered(surfaces, held)).IfNone(0u),
                    second = surface.Second.Bind(held => Numbered(surfaces, held)).IfNone(0u),
                };
            }

            material_graph stated = new() { nodes = (material_node*)Pinned(pins, nodes), count = (nuint)nodes.Length, formed = formed };
            material_graph* graph = &stated;
            material_program* made = null;
            material_program** program = &made;
            lock (library.Gate)
                return MaterialLibrary.Called(error => NativeMethods.material_program_create((material_library*)library.DangerousGetHandle(), graph, program, error),
                        surfaces.Map(static surface => surface.Stage))
                    .Map(_ => new MaterialProgram(*program, library, images));
        } finally {
            foreach (MemoryHandle pin in pins)
                pin.Dispose();
        }
    }

    private static void* Pinned<T>(List<MemoryHandle> pins, T[] values) {
        MemoryHandle pin = values.AsMemory().Pin();
        pins.Add(pin);
        return pin.Pointer;
    }

    // --- [BAKING]

    public IO<Unit> Bake(MaterialBaking baking) => IO.lift(() => Baked(baking));

    public IO<MaterialMaps> Read(PassEncoder encoder, MaterialBaking baking, Seq<material_property> properties, float gutterPixels = 0f)
        => (from extent in IO.lift(PixelExtent.Validated(int.CreateSaturating(baking.Domain.width), int.CreateSaturating(baking.Domain.height)))
            from planes in properties.Distinct().Strict().MapM(property =>
                use(IO.lift(() => encoder.Textures.Mapped(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))))
                    .Map(lease => new MaterialPlane(property, lease.Texture)))
            from baked in Bake(baking with { Planes = planes })
            from donors in baking.Positions.Filter(_ => gutterPixels >= 1f).Match(
                Some: positions => encoder.AtlasDonors(positions, extent, gutterPixels).Map(Some), None: static () => IO.pure(Option<IMTLBuffer>.None))
            from maps in IO.lift(() => MaterialMaps.Of(material_texel.Unformed, toHashMap(planes.Map(plane => (plane.Property, Read(plane.Texture, extent, donors))).Strict())))
            select maps).Bracket();

    private static PixelFrame Read(IMTLTexture texture, PixelExtent extent, Option<IMTLBuffer> donors)
        => new(default, extent, extent, new PixelContent.Values(), pixels => {
            fixed (float* first = pixels) {
                nint start = (nint)first;
                texture.GetBytes(start, (nuint)(extent.Width * sizeof(Vector4)), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
                donors.Iter(nearest => ParallelHelper.For(0, extent.Width * extent.Height, new Padded(start, nearest.Contents)));
            }
        });

    private Fin<Unit> Baked(MaterialBaking baking) {
        Span<material_plane> planes = stackalloc material_plane[baking.Planes.Count];
        for (int i = 0; i < planes.Length; i++)
            planes[i] = new material_plane {
                texture = (void*)(nint)baking.Planes[i].Texture.Handle, property = baking.Planes[i].Property, least = baking.Planes[i].Least, most = baking.Planes[i].Most,
            };
        Relief_weathering weathering = baking.Weathering.IfNone(default(Relief_weathering));
        fixed (material_plane* first = planes) {
            material_bake bake = new() {
                domain = baking.Domain with { positions = Pointer(baking.Positions), charts = Pointer(baking.Charts) },
                environment = baking.Environment with {
                    sky = Pointer(baking.Sky),
                    curvature = Pointer(baking.Curvature),
                    ground = Pointer(baking.Ground),
                    runoff = Pointer(baking.Runoff),
                    regions = Pointer(baking.Regions),
                    hardness = Pointer(baking.Hardness),
                    supply = Pointer(baking.Supply),
                    weathering = baking.Weathering.IsSome ? &weathering : null,
                },
                planes = first,
                plane_count = (nuint)planes.Length,
                rows = Pointer(baking.Rows.Map(static rows => rows.Texture)),
                row_mask = baking.Rows.Map(static rows => rows.Mask).IfNone(0u),
                pace = NativeMethods.scheduling_pace_shared with { command = (float)baking.Pace.Slice.TotalSeconds, share = (float)baking.Pace.Share },
            };
            material_bake* stated = &bake;
            Fin<Unit> baked = Called((program, error) => NativeMethods.material_program_bake(program, stated, error), baking);
            GC.KeepAlive(baking);
            return baked;
        }
    }

    private static void* Pointer(Option<IMTLTexture> texture) => (void*)texture.Map(static held => (nint)held.Handle).IfNone(0);

    // --- [SAMPLING]

    public IO<ImmutableArray<Vector4>> Sample(material_property property, ReadOnlyMemory<Vector3> metersInMaterial, UnitsNet.Length footprint)
        => IO.lift(() => {
            Vector4[] values = new Vector4[metersInMaterial.Length];
            fixed (Vector3* points = metersInMaterial.Span)
            fixed (Vector4* sampled = values) {
                Vector3* first = points;
                Vector4* written = sampled;
                return Called((program, error) => NativeMethods.material_program_sample(
                        program, first, (nuint)values.Length, (float)footprint.Meters, property, written, error), property)
                    .Map(_ => ImmutableCollectionsMarshal.AsImmutableArray(values));
            }
        });

    private delegate material_status ProgramCall(material_program* program, material_error** error);

    private Fin<Unit> Called(ProgramCall call, object subject) {
        bool held = false;
        try {
            DangerousAddRef(ref held);
            material_program* program = (material_program*)handle;
            lock (_library.Gate)
                return MaterialLibrary.Called(error => call(program, error), subject);
        } finally {
            if (held)
                DangerousRelease();
        }
    }
}
