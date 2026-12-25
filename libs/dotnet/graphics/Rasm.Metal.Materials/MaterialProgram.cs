using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Helpers;
using Metal;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MaterialPlane(material_property Property, IMTLTexture Texture, float Least = 0f, float Most = 0f);

public sealed record MaterialBaking(material_placement Placement) {
    public Seq<MaterialPlane> Planes { get; init; }
    public Option<(IMTLTexture Texture, uint Mask)> Rows { get; init; }
    public Option<IMTLTexture> Positions { get; init; }
    public Option<IMTLTexture> Charts { get; init; }
    public (metal_wrap_mode_code Across, metal_wrap_mode_code Down) Edges { get; init; } = (metal_wrap_mode_code.clamp, metal_wrap_mode_code.clamp);
    public UnitsNet.Length Overlap { get; init; }
    public UnitsNet.Length Feather { get; init; }
    public Option<IMTLTexture> Sky { get; init; }
    public (UnitsNet.Length Radius, uint Slices, uint Steps) SkySearch { get; init; }
    public Option<IMTLTexture> Curvature { get; init; }
    public UnitsNet.Length CurvatureRadius { get; init; }
    public Option<IMTLTexture> Ground { get; init; }
    public Option<IMTLTexture> Runoff { get; init; }
    public Option<IMTLTexture> Regions { get; init; }
    public Option<IMTLTexture> Hardness { get; init; }
    public Option<IMTLTexture> Supply { get; init; }
    public Option<(Relief_weathering Rates, uint Steps)> Weathering { get; init; }
    public GpuPace Pace { get; init; } = GpuPace.Default;
}

public sealed unsafe class MaterialProgram : SafeHandleZeroOrMinusOneIsInvalid {
    private delegate material_status ProgramCall(material_program* program, material_error** error);

    private delegate material_status BakeCall(material_program* program, material_bake* bake, material_error** error);

    private readonly struct Padded(nint pixels, nint donors) : IAction {
        public void Invoke(int i) {
            uint donor = ((uint*)donors)[i];
            ((Vector4*)pixels)[i] = ((Vector4*)pixels)[donor is uint.MaxValue ? i : (int)donor];
        }
    }

    private readonly MaterialLibrary _library;
    private readonly HashMap<PixelFrame, TextureLease> _images;
    private bool _disposing;

    private MaterialProgram(material_program* program, MaterialLibrary library, HashMap<PixelFrame, TextureLease> images) : base(ownsHandle: true) {
        (_library, _images) = (library, images);
        bool held = false;
        library.DangerousAddRef(ref held);
        SetHandle((nint)program);
    }

    protected override void Dispose(bool disposing) {
        _disposing = disposing;
        base.Dispose(disposing);
    }

    protected override bool ReleaseHandle() {
        NativeMethods.material_program_destroy((material_program*)handle);
        _library.DangerousRelease();
        _ = _disposing ? toSeq(_images.Values).Iter(static image => image.Dispose()) : unit;
        return true;
    }

    private Fin<Unit> Called(ProgramCall call, object subject)
        => MaterialLibrary.Held(this, () => _library.Called((_, error) => (call((material_program*)handle, error), unit), subject));

    // --- [COMPILATION]

    public static IO<MaterialProgram> Compiled(MaterialLibrary library, TexturePool textures, MaterialSurface surface, Option<MaterialSurface> formed = default)
        => (from surfaces in IO.lift(() => surface.Ordered)
            from images in surfaces.Bind(static node => node.Varying).Choose(static control => control.Image).Distinct().Strict()
                .MapM(image => use(IO.lift(() => Leased(textures, image))).Map(lease => (image, lease)))
            from created in IO.lift(() => Created(library, surfaces, formed, toHashMap(images)))
            select created).BracketFail();

    private static Fin<TextureLease> Leased(TexturePool textures, PixelFrame image)
        => image.Content.Encoding.Match(Some: _ => textures.Leased(image, ColorMetadata.LinearSrgb.Encoding), None: () => textures.Leased(image));

    private static Fin<MaterialProgram> Created(
        MaterialLibrary library, Seq<MaterialSurface> surfaces, Option<MaterialSurface> formed, HashMap<PixelFrame, TextureLease> images) {
        HashMap<MaterialSurface, uint> numbers = toHashMap(surfaces.Map(static (surface, index) => (surface, (uint)index + 1u)));
        using Pins pins = new();
        material_node[] nodes = surfaces.Map(surface => Node(pins, surface, numbers, images)).ToArray();
        material_node* first = pins.Of<material_node>(nodes);
        return from agreed in surfaces.Traverse(surface => library.Agreed(surface.Stage)).As()
               from relief in formed.Traverse(surface => numbers.Find(surface).ToFin(Fault.Of(ImagingReason.Missing, surface.Stage))).As()
               from made in library.Called((native, error) => {
                   material_graph graph = new() { nodes = first, count = (nuint)nodes.Length, formed = relief.IfNone(0u) };
                   material_program* program = null;
                   material_status status = NativeMethods.material_program_create(native, &graph, &program, error);
                   return (status, (nint)program);
               }, surfaces.Map(static surface => surface.Stage))
               select new MaterialProgram((material_program*)made, library, images);
    }

    private static material_node Node(Pins pins, MaterialSurface surface, HashMap<MaterialSurface, uint> numbers, HashMap<PixelFrame, TextureLease> images) {
        material_varying[] varying = surface.Varying.Map(row => row.Control with {
            field = row.Control.field with { image = (void*)row.Image.Map(image => (nint)images[image].Texture.Handle).IfNone((nint)row.Control.field.image) },
        }).ToArray();
        return new() {
            stage = pins.Text(surface.Stage.Name),
            record = pins.Of(surface.Controls.AsMemory()),
            size = (nuint)surface.Controls.Length,
            varying = pins.Of<material_varying>(varying),
            varying_count = (nuint)varying.Length,
            before = surface.Before.Bind(held => numbers.Find(held)).IfNone(0u),
            second = surface.Second.Bind(held => numbers.Find(held)).IfNone(0u),
        };
    }

    // --- [BAKING]

    public IO<Unit> Bake(MaterialBaking baking)
        => IO.lift(() => Stated(baking, static (program, bake, error) => NativeMethods.material_program_bake(program, bake, error)));

    public IO<Unit> Encode(IMTLCommandBuffer command, IMTLComputeCommandEncoder encoder, MaterialBaking baking)
        => IO.lift(() => Stated(baking, (program, bake, error) => {
            material_status status = NativeMethods.material_program_encode(program, (void*)(nint)encoder.Handle, bake, error);
            _ = status is material_status.done ? toSeq(_images.Values).Iter(image => ignore(image.Reading(command))) : unit;
            return status;
        }));

    public IO<MaterialMaps> Read(PassEncoder encoder, PixelExtent extent, MaterialBaking baking, Seq<material_property> properties, float gutterPixels = 0f)
        => (from planes in properties.Distinct().Strict().MapM(property =>
                use(IO.lift(() => encoder.Textures.Mapped(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))))
                    .Map(lease => new MaterialPlane(property, lease.Texture)))
            from baked in Bake(baking with { Planes = planes + baking.Planes })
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

    private Fin<Unit> Stated(MaterialBaking baking, BakeCall call)
        => (baking.Planes.Head.Map(static plane => plane.Texture) | baking.Rows.Map(static rows => rows.Texture))
            .ToFin(Fault.Of(ImagingReason.NoSamples, nameof(MaterialBaking.Planes)))
            .Bind(target => Called((program, error) => {
                material_plane[] planes = baking.Planes.Map(static plane => new material_plane {
                    texture = (void*)(nint)plane.Texture.Handle, property = plane.Property, least = plane.Least, most = plane.Most,
                }).ToArray();
                (Relief_weathering rates, uint steps) = baking.Weathering.IfNone((default(Relief_weathering), 0u));
                fixed (material_plane* first = planes) {
                    material_bake bake = new() {
                        domain = new() {
                            placement = baking.Placement,
                            positions = Pointer(baking.Positions),
                            charts = Pointer(baking.Charts),
                            width = (uint)target.Width,
                            height = (uint)target.Height,
                            across = baking.Edges.Across,
                            down = baking.Edges.Down,
                            overlap = (float)baking.Overlap.Meters,
                            feather = (float)baking.Feather.Meters,
                        },
                        environment = new() {
                            sky = Pointer(baking.Sky),
                            curvature = Pointer(baking.Curvature),
                            ground = Pointer(baking.Ground),
                            runoff = Pointer(baking.Runoff),
                            regions = Pointer(baking.Regions),
                            hardness = Pointer(baking.Hardness),
                            supply = Pointer(baking.Supply),
                            weathering = baking.Weathering.IsSome ? &rates : null,
                            weathering_steps = steps,
                            sky_radius = (float)baking.SkySearch.Radius.Meters,
                            curvature_radius = (float)baking.CurvatureRadius.Meters,
                            sky_slices = baking.SkySearch.Slices,
                            sky_steps = baking.SkySearch.Steps,
                        },
                        planes = first,
                        plane_count = (nuint)planes.Length,
                        rows = Pointer(baking.Rows.Map(static rows => rows.Texture)),
                        row_mask = baking.Rows.Map(static rows => rows.Mask).IfNone(0u),
                        pace = NativeMethods.scheduling_pace_shared with { command = (float)baking.Pace.Slice.TotalSeconds, share = (float)baking.Pace.Share },
                    };
                    material_status status = call(program, &bake, error);
                    GC.KeepAlive(baking);
                    return status;
                }
            }, (target.Width, target.Height, baking.Planes.Map(static plane => plane.Property))));

    private static void* Pointer(Option<IMTLTexture> texture) => (void*)texture.Map(static held => (nint)held.Handle).IfNone(0);

    // --- [SAMPLING]

    public IO<ImmutableArray<Vector4>> Sample(material_property property, ReadOnlyMemory<Vector3> metersInMaterial, UnitsNet.Length footprint)
        => IO.lift(() => {
            Vector4[] values = new Vector4[metersInMaterial.Length];
            return Called((program, error) => {
                fixed (Vector3* points = metersInMaterial.Span)
                fixed (Vector4* sampled = values)
                    return NativeMethods.material_program_sample(program, points, (nuint)values.Length, (float)footprint.Meters, property, sampled, error);
            }, property).Map(_ => ImmutableCollectionsMarshal.AsImmutableArray(values));
        });
}
