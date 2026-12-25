using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Helpers;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MaterialPlane(material_property Property, IMTLTexture Texture, float Least = 0f, float Most = 0f);

public readonly union MaterialSource(MaterialSurface, MaterialDesign);

public sealed record MaterialAtlas(IMTLTexture Positions, Option<IMTLTexture> Charts = default) {
    public float Gutter { get; init; } = 8f;
}

public sealed record MaterialGiven {
    public Option<IMTLTexture> Relief { get; init; }
    public Option<IMTLTexture> Normals { get; init; }
    public Option<IMTLTexture> Sky { get; init; }
    public Option<IMTLTexture> Curvature { get; init; }
    public Option<IMTLTexture> Ground { get; init; }
    public Option<IMTLTexture> Runoff { get; init; }
    public Option<IMTLTexture> Regions { get; init; }
    public Option<IMTLTexture> Hardness { get; init; }
    public Option<IMTLTexture> Supply { get; init; }
}

public sealed record MaterialPasses {
    public Option<Relief_relaxation> Relaxation { get; init; }
    public Option<Relief_exposure> Exposure { get; init; }
    public Option<Relief_weathering> Weathering { get; init; }
    public Option<material_wash> Wash { get; init; }
    public Option<material_grouping> Grouping { get; init; }
    public Option<(material_outline Outline, IMTLTexture Mask)> Outline { get; init; }
    public UnitsNet.Length Finest { get; init; }
}

public sealed record MaterialBaking(material_placement Placement) {
    public Seq<MaterialPlane> Planes { get; init; }
    public Option<(IMTLTexture Texture, uint Mask)> Rows { get; init; }
    public Option<MaterialAtlas> Atlas { get; init; }
    public (metal_wrap_mode_code Across, metal_wrap_mode_code Down) Edges { get; init; } = (metal_wrap_mode_code.clamp, metal_wrap_mode_code.clamp);
    public UnitsNet.Length Overlap { get; init; }
    public UnitsNet.Length Feather { get; init; }
    public MaterialGiven Given { get; init; } = new();
    public MaterialPasses Passes { get; init; } = new();
    public GpuPace Pace { get; init; } = GpuPace.Default;
}

public sealed unsafe class MaterialProgram : MaterialHandle {
    private delegate material_status ProgramCall(material_program* program, material_error** error);

    private delegate material_status BakeCall(material_program* program, material_bake* bake, material_error** error);

    private readonly struct Padded(nint pixels, nint donors) : IAction {
        public void Invoke(int i) {
            uint donor = ((uint*)donors)[i];
            ((Vector4*)pixels)[i] = ((Vector4*)pixels)[donor is uint.MaxValue ? i : (int)donor];
        }
    }

    private readonly HashMap<PixelFrame, TextureLease> _images;
    private bool _disposing;

    private MaterialProgram(material_program* program, MaterialLibrary library, HashMap<PixelFrame, TextureLease> images) : base(library, (nint)program) => _images = images;

    protected override void Dispose(bool disposing) {
        _disposing = disposing;
        base.Dispose(disposing);
    }

    private protected override void Destroy() {
        NativeMethods.material_program_destroy((material_program*)handle);
        _ = _disposing ? toSeq(_images.Values).Iter(static image => image.Dispose()) : unit;
    }

    private Fin<Unit> Called(ProgramCall call, object subject)
        => MaterialLibrary.Held(this, () => Library.Called((_, error) => (call((material_program*)handle, error), unit), subject));

    // --- [COMPILATION]

    public static IO<MaterialProgram> Compiled(MaterialLibrary library, TexturePool textures, MaterialSource material, Func<string, IO<PixelFrame>>? opened = null)
        => material switch {
            MaterialSurface surface => from surfaces in IO.lift(() => surface.Ordered)
                                       from program in Lent(textures, surfaces.Bind(static node => node.Varying).Choose(static control => control.Image), images => Created(library, surfaces, surface.Formed, images))
                                       select program,
            MaterialDesign design => from pictures in design.Images.MapM(opened ?? (static path => ImageFile.Read(path)))
                                     from program in Lent(textures, pictures, images => Created(library, design, pictures.Map(picture => images[picture].Texture).Strict(), images))
                                     select program,
        };

    private static IO<MaterialProgram> Lent(TexturePool textures, Seq<PixelFrame> pictures, Func<HashMap<PixelFrame, TextureLease>, Fin<MaterialProgram>> create)
        => (from images in pictures.Distinct().Strict().MapM(image => use(IO.lift(() => Leased(textures, image))).Map(lease => (image, lease)))
            from created in IO.lift(() => create(toHashMap(images)))
            select created).BracketFail();

    private static Fin<TextureLease> Leased(TexturePool textures, PixelFrame image)
        => image.Content.Encoding.Match(Some: _ => textures.Leased(image, ColorMetadata.LinearSrgb.Encoding), None: () => textures.Leased(image));

    private static Fin<MaterialProgram> Created(
        MaterialLibrary library, Seq<MaterialSurface> surfaces, MaterialSurface formed, HashMap<PixelFrame, TextureLease> images) {
        HashMap<MaterialSurface, uint> numbers = toHashMap(surfaces.Map(static (surface, index) => (surface, (uint)index + 1u)));
        using Pins pins = new();
        material_node[] nodes = surfaces.Map(surface => Node(pins, surface, numbers, images)).ToArray();
        material_node* first = pins.Of<material_node>(nodes);
        return numbers.Find(formed).ToFin(Fault.Of(ImagingReason.Missing, formed.Stage)).Bind(relief => {
            material_graph graph = new() { nodes = first, count = (nuint)nodes.Length, formed = relief };
            return Created(library, &graph, surfaces.Map(static surface => surface.Stage), images);
        });
    }

    private static Fin<MaterialProgram> Created(MaterialLibrary library, MaterialDesign design, Seq<IMTLTexture> pictures, HashMap<PixelFrame, TextureLease> images)
        => design.Read.ToFin(Fault.Of(MetalReason.Missing, nameof(MaterialLibrary))).Bind(held => MaterialLibrary.Held(held, () => {
            pictures.Iter((texture, index) => NativeMethods.material_design_image_set(held.Native, (nuint)index, (void*)(nint)texture.Handle));
            Fin<MaterialProgram> made = Created(library, NativeMethods.material_design_graph_read(held.Native), design.Steps.Map(static step => step.Stage.Name), images);
            pictures.Iter((_, index) => NativeMethods.material_design_image_set(held.Native, (nuint)index, null));
            return made;
        }));

    private static Fin<MaterialProgram> Created(MaterialLibrary library, material_graph* graph, object subject, HashMap<PixelFrame, TextureLease> images)
        => library.Called((native, error) => {
            material_program* program = null;
            return (NativeMethods.material_program_create(native, graph, &program, error), (nint)program);
        }, subject).Map(made => new MaterialProgram((material_program*)made, library, images));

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

    internal MaterialBaking Standing(Option<UnitsNet.Length> width, PixelExtent extent, Option<MaterialAtlas> atlas) {
        material_graph* graph = NativeMethods.material_program_graph_read((material_program*)handle);
        Seq<MaterialStage> stages = toSeq(MaterialLibrary.Nodes(graph).ToArray()).Choose(static node => MaterialListing.Current.Stage(MaterialLibrary.Text(node.stage))).Strict();
        Option<MaterialStage> substance = toSeq(stages.Reverse()).Find(static stage => stage.Role is material_role.substance) || stages.Last;
        UnitsNet.Length span = width.IfNone(() => UnitsNet.Length.FromMeters(substance.Map(static stage => stage.Width).IfNone(1f)));
        UnitsNet.Length reach = graph->formed is 0 || graph->formed == graph->count ? UnitsNet.Length.Zero : span / 16d;
        metal_wrap_mode_code edge = atlas.IsSome ? metal_wrap_mode_code.clamp : metal_wrap_mode_code.periodic;
        return new(new material_placement { texel = atlas.IsSome ? 0f : (float)(span.Meters / extent.Width), turn = Quaternion.Identity }) {
            Atlas = atlas, Edges = (edge, edge), Overlap = span / 8d,
            Passes = new() { Exposure = reach == UnitsNet.Length.Zero ? None : Some(new Relief_exposure { radius = (float)reach.Meters }), Finest = reach / 256d },
        };
    }

    public IO<MaterialMaps> Read(PassEncoder encoder, PixelExtent extent, MaterialBaking baking, Seq<material_property> properties)
        => (from planes in properties.Distinct().Strict().MapM(property => use(IO.lift(() => encoder.Textures.Mapped(Shape(extent, property.Channel.Lanes))))
                .Map(lease => new MaterialPlane(property, lease.Texture)))
            from baked in Bake(baking with { Planes = planes + baking.Planes })
            from donors in baking.Atlas.Filter(static atlas => atlas.Gutter >= 1f).Match(
                Some: atlas => encoder.AtlasDonors(atlas.Positions, extent, atlas.Gutter).Map(Some), None: static () => IO.pure(Option<IMTLBuffer>.None))
            from maps in IO.lift(() => Gathered(planes.Map(plane => (plane.Property, Pixels: Read(plane.Texture, extent, plane.Property.Channel.Lanes, new PixelContent.Values(), donors))).Strict()))
            select maps with { Span = UnitsNet.Length.FromMeters(baking.Placement.texel * extent.Width) }).Bracket();

    internal static TextureShape Shape(PixelExtent extent, int lanes)
        => new(extent, lanes switch { 1 => MTLPixelFormat.R32Float, 2 => MTLPixelFormat.RG32Float, _ => MTLPixelFormat.RGBA32Float }, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);

    private static Fin<MaterialMaps> Gathered(Seq<(material_property Property, PixelFrame Pixels)> planes) {
        (Seq<(material_property Property, PixelFrame Pixels)> even, Seq<(material_property Property, PixelFrame Pixels)> varied) = planes.Partition(static plane
            => !plane.Property.Channel.Derived && plane.Property is not material_property.coat_height && Even(plane.Pixels.Block)) switch { var (first, second) => (toSeq(first).Strict(), toSeq(second).Strict()) };
        return MaterialMaps.Of(
            even.Fold(material_texel.Unformed, static (texel, plane) => texel.With(plane.Property, plane.Pixels.Block[..plane.Property.Channel.Lanes])),
            toHashMap(varied.IsEmpty ? even.Take(1) : varied));

        static bool Even(ReadOnlySpan<float> pixels) => MemoryMarshal.Cast<float, Int128>(pixels) is var texels && texels[1..].SequenceEqual(texels[..^1]);
    }

    internal static PixelFrame Read(IMTLTexture texture, PixelExtent extent, int lanes, PixelContent content, Option<IMTLBuffer> donors)
        => new(default, extent, extent, content, pixels => {
            int stored = lanes > 2 ? 4 : lanes;
            Span<float> tail = pixels[^(extent.Width * extent.Height * stored)..];
            fixed (float* first = pixels)
            fixed (float* packed = tail) {
                texture.GetBytes((nint)packed, (nuint)(extent.Width * stored * sizeof(float)), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
                nint start = (nint)first;
                nint source = (nint)packed;
                _ = stored is 4 ? unit : Spread(new Span<float>((void*)start, pixels.Length), new ReadOnlySpan<float>((void*)source, tail.Length), stored);
                donors.Iter(nearest => ParallelHelper.For(0, extent.Width * extent.Height, new Padded(start, nearest.Contents)));
            }
        });

    private static Unit Spread(Span<float> pixels, ReadOnlySpan<float> packed, int lanes) {
        for (int at = 0; at < packed.Length / lanes; at++) {
            Vector4 texel = new(packed[at * lanes], lanes > 1 ? packed[at * lanes + 1] : 0f, 0f, 0f);
            texel.CopyTo(pixels[(4 * at)..]);
        }
        return unit;
    }

    internal IO<Unit> Pictured(IMTLTexture picture, Option<material_sheet> sheet)
        => IO.lift(() => Called((program, error) => {
            material_sheet_layer layer = new() { program = program };
            material_sheet stated = sheet.IfNone(NativeMethods.material_sheet_quick with { views = material_view_flags.whole });
            return NativeMethods.material_sheet_preview(&layer, 1, &stated, null, (void*)(nint)picture.Handle, error);
        }, nameof(material_sheet)));

    private Fin<Unit> Stated(MaterialBaking baking, BakeCall call)
        => (baking.Planes.Head.Map(static plane => plane.Texture) | baking.Rows.Map(static rows => rows.Texture))
            .ToFin(Fault.Of(ImagingReason.NoSamples, nameof(MaterialBaking.Planes)))
            .Bind(target => Called((program, error) => {
                material_plane[] planes = baking.Planes.Map(static plane => new material_plane {
                    texture = (void*)(nint)plane.Texture.Handle, property = plane.Property, least = plane.Least, most = plane.Most,
                }).ToArray();
                Relief_relaxation relaxation = baking.Passes.Relaxation.IfNone(default(Relief_relaxation));
                Relief_exposure exposure = baking.Passes.Exposure.IfNone(default(Relief_exposure));
                Relief_weathering weathering = baking.Passes.Weathering.IfNone(default(Relief_weathering));
                material_wash wash = baking.Passes.Wash.IfNone(default(material_wash));
                material_grouping grouping = baking.Passes.Grouping.IfNone(default(material_grouping));
                material_outline outline = baking.Passes.Outline.Map(static held => held.Outline with { mask = (void*)(nint)held.Mask.Handle }).IfNone(default(material_outline));
                fixed (material_plane* first = planes) {
                    material_bake bake = new() {
                        domain = new() {
                            placement = baking.Placement,
                            positions = Pointer(baking.Atlas.Map(static atlas => atlas.Positions)),
                            charts = Pointer(baking.Atlas.Bind(static atlas => atlas.Charts)),
                            width = (uint)target.Width,
                            height = (uint)target.Height,
                            across = baking.Edges.Across,
                            down = baking.Edges.Down,
                            overlap = (float)baking.Overlap.Meters,
                            feather = (float)baking.Feather.Meters,
                        },
                        environment = new() {
                            given = new() {
                                relief = Pointer(baking.Given.Relief),
                                normals = Pointer(baking.Given.Normals),
                                sky = Pointer(baking.Given.Sky),
                                curvature = Pointer(baking.Given.Curvature),
                                ground = Pointer(baking.Given.Ground),
                                runoff = Pointer(baking.Given.Runoff),
                                regions = Pointer(baking.Given.Regions),
                                hardness = Pointer(baking.Given.Hardness),
                                supply = Pointer(baking.Given.Supply),
                            },
                            passes = new() {
                                relaxation = baking.Passes.Relaxation.IsSome ? &relaxation : null,
                                exposure = baking.Passes.Exposure.IsSome ? &exposure : null,
                                weathering = baking.Passes.Weathering.IsSome ? &weathering : null,
                                wash = baking.Passes.Wash.IsSome ? &wash : null,
                                grouping = baking.Passes.Grouping.IsSome ? &grouping : null,
                                outline = baking.Passes.Outline.IsSome ? &outline : null,
                                finest = (float)baking.Passes.Finest.Meters,
                            },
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
