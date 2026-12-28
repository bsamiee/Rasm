using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MaterialPlane(material_property Property, IMTLTexture Texture, float Least = 0f, float Most = 0f);

public readonly union MaterialSource(MaterialSurface, MaterialDesign);

public sealed record MaterialAtlas(IMTLTexture Positions, UnitsNet.Length Pitch, Option<IMTLTexture> Charts = default) {
    public uint Gutter { get; init; } = 8u;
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
    public Option<IMTLTexture> Mesh { get; init; }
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
    public Option<PixelExtent> Source { get; init; }
    public metal_grid_origin First { get; init; }
    public uint Reduction { get; init; } = 1u;
    public Seq<MaterialPlane> Planes { get; init; }
    public Option<(IMTLTexture Texture, uint Mask)> Rows { get; init; }
    public Option<MaterialAtlas> Atlas { get; init; }
    public (WrapMode Across, WrapMode Down) Edges { get; init; } = (WrapMode.Clamp, WrapMode.Clamp);
    public UnitsNet.Length Pitch => Atlas.Map(static atlas => atlas.Pitch).IfNone(() => UnitsNet.Length.FromMeters(Placement.texel));
    public UnitsNet.Length Overlap { get; init; }
    public UnitsNet.Length Feather { get; init; }
    public MaterialGiven Given { get; init; } = new();
    public MaterialPasses Passes { get; init; } = new();
    public GpuPace Pace { get; init; } = GpuPace.Default;
}

public sealed unsafe class MaterialProgram : MaterialHandle {
    private delegate material_status ProgramCall(material_program* program, material_error** error);

    private readonly Seq<TextureLease> _images;
    private readonly bool _weathered;
    private bool _returnImages;

    public UnitsNet.Length Width { get; }

    private MaterialProgram(material_program* program, MaterialLibrary library, Seq<TextureLease> images) : base(library, (nint)program) {
        _images = images;
        material_graph* graph = MaterialLibrary.Table->program_graph_read(program);
        Width = library.Width(graph);
        _weathered = graph->formed > 0 && graph->formed < graph->count;
    }

    protected override void Dispose(bool disposing) {
        _returnImages = disposing;
        base.Dispose(disposing);
    }

    protected override void Destroy(nint value) {
        try {
            MaterialLibrary.Table->program_destroy((material_program*)value);
        } finally {
            if (_returnImages)
                _images.Map(static image => Try.lift(image.Dispose).Run()).Strict().Traverse(identity).As().ThrowIfFail();
        }
    }

    private Fin<Unit> Called(ProgramCall call, object subject, Seq<TextureLease> supplied = default, IMTLCommandBuffer? command = null)
        => Retained(() => Library.Called((_, error) => {
            material_status status = call((material_program*)handle, error);
            if (status is material_status.done && command is not null) {
                try {
                    return (status, _images.Iter(image => ignore(image.Reading(command))));
                } catch {
                    Retire();
                    throw;
                }
            }

            return (status, status is material_status.stalled || command is not null ? Retire() : unit);

            Unit Retire() => (_images + supplied).Iter(static lease => ignore(lease.Reading()));
        }, subject));

    // --- [COMPILATION]

    public static IO<MaterialProgram> Compiled(MaterialLibrary library, TexturePool textures, MaterialSource material, Func<MaterialImage, IO<PixelFrame>>? opened = null)
        => IO.lift(() => library.Compatible(textures.Device)).Bind(_ => material switch {
            MaterialSurface surface => IO.lift(() => surface.Ordered).Bind(surfaces => Lent(
                textures, surfaces.Bind(node => node.Varying.Choose(row => Binding(library, node, row))),
                static image => IO.pure(Interpreted(image.Pixels, image.Color)),
                images => Created(library, surfaces, surface.Formed(library.Stage), images))),
            MaterialDesign design => from held in IO.lift(design.Bound)
                                     from owned in IO.lift(Fault.Unless(ReferenceEquals(held.Library, library), MetalReason.Invalid, nameof(MaterialDesign)))
                                     let bindings = design.ImageBindings
                                     from program in Lent(textures, bindings,
                                         image => opened is null ? image.Open() : opened(image).Map(frame => Interpreted(frame, image.Color)),
                                         images => Created(held, bindings, images))
                                     select program,
        });

    private static Option<(PixelFrame Pixels, bool Color)> Binding(MaterialLibrary library, MaterialSurface surface, (material_varying Control, Option<PixelFrame> Image) row)
        => row.Image.Map(frame => (frame, library.Stage(surface.Stage.Name).Exists(stage => stage.IsColor(row.Control))));

    private static PixelFrame Interpreted(PixelFrame frame, bool color) => color || frame.Content is PixelContent.Values ? frame : frame.As(new PixelContent.Values());

    private static IO<MaterialProgram> Lent<T>(TexturePool textures, Seq<T> pictures, Func<T, IO<PixelFrame>> open,
        Func<HashMap<T, TextureLease>, Fin<MaterialProgram>> create) where T : notnull
        => pictures.Distinct().MapM(image => open(image).Bind(frame => use(IO.lift(() => Leased(textures, frame)))).Map(lease => (image, lease)))
            .Bind(images => IO.lift(() => create(toHashMap(images)))).BracketFail();

    private static Fin<TextureLease> Leased(TexturePool textures, PixelFrame image)
        => image.Content.Encoding.Match(Some: _ => textures.Leased(image, ColorMetadata.LinearSrgb.Encoding), None: () => textures.Leased(image));

    private static Fin<MaterialProgram> Created(
        MaterialLibrary library, Seq<MaterialSurface> surfaces, MaterialSurface formed, HashMap<(PixelFrame Pixels, bool Color), TextureLease> images) {
        HashMap<MaterialSurface, uint> numbers = toHashMap(surfaces.Map(static (surface, index) => (surface, (uint)index + 1u)));
        float width = (float)MaterialLibrary.Width(surfaces.Choose(surface => library.Stage(surface.Stage.Name))).Meters;
        using PinnedMemory pins = new();
        material_node[] nodes = [.. surfaces.Map(surface => Node(library, pins, surface, numbers, images, width))];
        material_node* first = pins.Of<material_node>(nodes);
        return numbers.Find(formed).ToFin(Fault.Of(ImagingReason.Missing, formed.Stage.Name)).Bind(relief => {
            material_graph graph = new() { nodes = first, count = (nuint)nodes.Length, formed = relief };
            return Created(library, &graph, surfaces.Map(static surface => surface.Stage.Name), toSeq(images.Values).Strict());
        });
    }

    private static Fin<MaterialProgram> Created(MaterialDesign.Held design, Seq<MaterialImage> bindings, HashMap<MaterialImage, TextureLease> images) {
        Seq<TextureLease> leases = toSeq(images.Values).Strict();
        return bindings.Traverse(image => images.Find(image).Map(static lease => (nint)lease.Texture.Handle).ToFin(Fault.Of(ImagingReason.Missing, image.Path))).As()
            .Bind(handles => design.Retained(() => design.Library.Created((_, error) => {
                material_program* program = null;
                fixed (nint* bound = handles.AsSpan())
                    return (MaterialLibrary.Table->design_compile(design.Native, (void**)bound, (nuint)handles.Count, null, &program, error), (nint)program);
            }, design.Steps.Map(static step => step.Stage.Name), made => new MaterialProgram((material_program*)made, design.Library, leases))));
    }

    private static Fin<MaterialProgram> Created(MaterialLibrary library, material_graph* graph, object subject, Seq<TextureLease> images)
        => library.Created((native, error) => {
            material_program* program = null;
            return (MaterialLibrary.Table->program_create(native, graph, &program, error), (nint)program);
        }, subject, made => new MaterialProgram((material_program*)made, library, images));

    private static material_node Node(MaterialLibrary library, PinnedMemory pins, MaterialSurface surface, HashMap<MaterialSurface, uint> numbers,
        HashMap<(PixelFrame Pixels, bool Color), TextureLease> images, float width) {
        material_varying[] varying = [.. surface.Varying.Map(row => row.Control with {
            field = Binding(library, surface, row).Bind(images.Find).Map(lease => row.Control.field with {
                image = (void*)(nint)lease.Texture.Handle,
                scale = row.Control.field switch {
                    { space: material_field_space.automatic, scale: 0f } => width,
                    var field => field.scale,
                },
            }).IfNone(row.Control.field),
        })];
        return new() {
            stage = pins.Text(surface.Stage.Name),
            record = pins.Of(surface.Controls.AsMemory()),
            size = (nuint)surface.Controls.Length,
            varying = pins.Of<material_varying>(varying),
            varying_count = (nuint)varying.Length,
            before = surface.Before.Bind(numbers.Find).IfNone(0u),
            second = surface.Second.Bind(numbers.Find).IfNone(0u),
        };
    }

    // --- [BAKING]

    public IO<Unit> Bake(MaterialBaking baking) => IO.lift(() => Stated(baking));

    public IO<Unit> Encode(IMTLCommandBuffer command, MaterialBaking baking)
        => IO.lift(() => Library.Compatible(command.Device).Bind(_ => Stated(baking, command: command)));

    public MaterialBaking Baking(PixelExtent extent, Option<UnitsNet.Length> width = default, Option<MaterialAtlas> atlas = default) {
        UnitsNet.Length pitch = atlas.Map(static placed => placed.Pitch).IfNone(() => width.IfNone(Width) / extent.Width);
        UnitsNet.Length shortest = pitch * int.Min(extent.Width, extent.Height);
        (WrapMode edge, UnitsNet.Length overlap) = atlas.IsSome switch {
            true => (WrapMode.Clamp, UnitsNet.Length.Zero),
            false => (WrapMode.Periodic, shortest / 8d),
        };
        return new MaterialBaking(new material_placement { texel = (float)pitch.Meters, turn = Quaternion.Identity }) {
            Atlas = atlas, Edges = (edge, edge), Overlap = overlap,
            Passes = _weathered switch { true => new() { Exposure = Some(default(Relief_exposure)), Finest = shortest / 1024d }, false => new() },
        };
    }

    public IO<MaterialMaps> Read(MetalRenderer renderer, PixelExtent extent, MaterialBaking baking, Seq<material_property> properties)
        => IO.lift(() => Library.Compatible(renderer.Device)).Bind(_ => Read(renderer.Textures, extent, baking, properties, properties));

    public IO<MaterialMaps> Read(PixelExtent extent, MaterialBaking baking, TextureProfile profile)
        => (from requested in IO.lift(profile.Properties)
            from textures in use(() => new TexturePool(Library.Device, Some(0L)))
            let terms = material_texel.Stored.Filter(static channel => (uint)channel.Property * sizeof(float) < sizeof(metal_surface_properties) || !channel.Inputs.IsEmpty)
            from maps in Read(textures, extent, baking, requested, requested + requested.Bind(static property => property.Sources) + terms.Map(static channel => channel.Property))
            select maps).Bracket();

    private IO<MaterialMaps> Read(TexturePool textures, PixelExtent extent, MaterialBaking baking, Seq<material_property> requested, Seq<material_property> properties)
        => from sizes in IO.lift(Sized(textures, extent, properties))
           from result in Batches(textures, extent, baking, sizes, (Values: MaterialValues.Empty, Planes: HashMap<material_property, PixelFrame>()),
               (held, planes) => IO.lift(() => {
                   MaterialValues values = Measured(held.Values, planes, extent, Some(requested));
                   Seq<MaterialPlane> selected = planes.Filter(plane => requested.Exists(property => property == plane.Property) && !values.Includes(plane.Property)).Strict();
                   Seq<MaterialPlane> stored = (held.Planes.IsEmpty, selected.IsEmpty) switch {
                       (true, true) => planes.Filter(plane => requested.Exists(property => property == plane.Property)).Take(1),
                       _ => selected,
                   };
                   return (Values: values, Planes: stored.Fold(selected.IsEmpty ? held.Planes : held.Planes.RemoveRange(held.Values.Properties), (raster, plane) =>
                       raster.Add(plane.Property, Read(plane.Texture, extent, plane.Property.Channel.Lanes, new PixelContent.Values()))));
               }))
           from maps in IO.lift(MaterialMaps.Of(result.Values, result.Planes))
           select maps with { Span = baking.Pitch * uint.Max(1u, baking.Reduction) * extent.Width, Edges = baking.Edges };

    private IO<T> Baked<T>(TexturePool textures, PixelExtent extent, MaterialBaking baking, Seq<material_property> properties, Func<Seq<MaterialPlane>, IO<T>> read)
        => (from destinations in properties.MapM(property => use(IO.lift(() => textures.Mapped(Shape(extent, property.Channel.Lanes))))
                .Map(lease => (Lease: lease, Plane: new MaterialPlane(property, lease.Texture))))
            let planes = destinations.Map(static item => item.Plane).Strict()
            from baked in IO.lift(() => Stated(baking with { Planes = planes + baking.Planes }, destinations.Map(static item => item.Lease)))
            from result in read(planes)
            select result).Bracket();

    public IO<Unit> Archive(Stream stream, PixelExtent extent, UnitsNet.Length span, MaterialBaking baking, Seq<material_property> properties) {
        return (from textures in use(() => new TexturePool(Library.Device, Some(0L)))
                from sizes in IO.lift(Sized(textures, extent, properties))
                from written in (sizes.Sum(static item => item.Bytes) <= Available) switch {
                    true => Baked(textures, extent, baking, sizes.Map(static item => item.Property), planes => {
                        MaterialValues values = Measured(MaterialValues.Empty, planes, extent);
                        Seq<MaterialPlane> varying = planes.Filter(plane => !values.Includes(plane.Property)).Strict();
                        Seq<MaterialPlane> stored = varying.IsEmpty switch { true => planes.Take(1), false => varying };
                        return MaterialExr.Write(stream, extent, span, values, stored.Map(static plane => plane.Property), write => Store(write, stored), baking.Edges);
                    }),
                    false => from values in Batches(textures, extent, baking, sizes.Filter(static item => !item.Property.Channel.Derived), MaterialValues.Empty,
                                 (held, planes) => IO.lift(() => Measured(held, planes, extent)))
                             let varying = sizes.Filter(item => !values.Includes(item.Property)).Strict()
                             let stored = varying.IsEmpty switch { true => sizes.Take(1), false => varying }
                             from saved in MaterialExr.Write(stream, extent, span, values, stored.Map(static item => item.Property),
                                 write => Batches(textures, extent, baking, stored, unit, (_, planes) => Store(write, planes)), baking.Edges)
                             select saved,
                }
                select written).Bracket();

        IO<Unit> Store(Func<material_property, Func<ReadOnlySpan2D<float>>, IO<Unit>> write, Seq<MaterialPlane> planes)
            => planes.IterM(plane => write(plane.Property, Samples(plane.Texture, extent, plane.Property.Channel.Lanes)));
    }

    private long Available => ((long)Library.Device.RecommendedMaxWorkingSetSize - (long)Library.Device.CurrentAllocatedSize) / 2;

    private static Fin<Seq<(material_property Property, long Bytes)>> Sized(TexturePool textures, PixelExtent extent, Seq<material_property> properties)
        => properties.Distinct().Strict().Traverse(property => textures.MappedBytes(Shape(extent, property.Channel.Lanes)).Map(bytes => (property, bytes))).As();

    private IO<T> Batches<T>(TexturePool textures, PixelExtent extent, MaterialBaking baking, Seq<(material_property Property, long Bytes)> remaining, T state,
        Func<T, Seq<MaterialPlane>, IO<T>> read)
        => remaining.IsEmpty switch {
            true => IO.pure(state),
            false => from available in IO.lift(() => Available)
                     let batch = remaining.FoldWhile((Bytes: 0L, Properties: Seq<material_property>()),
                         static (held, next) => (held.Bytes + next.Bytes, held.Properties.Add(next.Property)),
                         step => step.State.Bytes + step.Value.Bytes <= available)
                     from room in IO.lift(Fault.Unless(!batch.Properties.IsEmpty, MetalReason.OutOfMemory, (available, remaining[0])))
                     from stored in Baked(textures, extent, baking, batch.Properties, planes => read(state, planes))
                     from rest in Batches(textures, extent, baking, remaining.Skip(batch.Properties.Count), stored, read)
                     select rest,
        };

    internal static TextureShape Shape(PixelExtent extent, int lanes)
        => new(extent, lanes switch { 1 => MTLPixelFormat.R32Float, 2 => MTLPixelFormat.RG32Float, _ => MTLPixelFormat.RGBA32Float }, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);

    private static MaterialValues Measured(MaterialValues values, Seq<MaterialPlane> planes, PixelExtent extent, Option<Seq<material_property>> requested = default)
        => planes.Fold(values, (held, plane) => held.Measured(plane.Property, extent.Width, Samples(plane.Texture, extent, plane.Property.Channel.Lanes),
            components: requested.Exists(kept => !kept.Exists(property => property == plane.Property))));

    private static int Stored(int lanes) => lanes switch { 3 => 4, _ => lanes };

    private static Func<ReadOnlySpan2D<float>> Samples(IMTLTexture texture, PixelExtent extent, int lanes) {
        nint address = texture.Buffer!.Contents + (nint)texture.BufferOffset;
        int width = extent.Width * Stored(lanes);
        int pitch = (int)texture.BufferBytesPerRow / sizeof(float) - width;
        return () => new ReadOnlySpan2D<float>((void*)address, extent.Height, width, pitch);
    }

    internal static PixelFrame Read(IMTLTexture texture, PixelExtent extent, int lanes, PixelContent content) {
        int stored = Stored(lanes);
        Func<ReadOnlySpan2D<float>> samples = Samples(texture, extent, lanes);
        return new(default, extent, extent, content, stored switch {
            4 => pixels => samples().CopyTo(pixels),
            _ => Expanded,
        });

        void Expanded(Span<float> pixels) {
            ReadOnlySpan2D<float> rows = samples();
            Span2D<float> target = pixels.AsSpan2D(extent.Width * extent.Height, 4);
            target[.., stored..].Clear();
            for (int row = 0; row < extent.Height; row++)
                rows.GetRowSpan(row).AsSpan2D(extent.Width, stored).CopyTo(target.Slice(row * extent.Width, 0, extent.Width, stored));
        }
    }

    internal IO<Unit> Pictured(TextureLease picture, Option<material_sheet> sheet)
        => IO.lift(() => Called((program, error) => {
            material_sheet_layer layer = new() { program = program };
            material_sheet stated = sheet.IfNone(() => MaterialLibrary.QuickSheet with {
                views = material_view_flags.whole,
                size = (float)Width.Meters,
            });
            return MaterialLibrary.Table->sheet_preview(&layer, 1, &stated, null, (void*)(nint)picture.Texture.Handle, error);
        }, nameof(material_sheet), [picture]));

    private Fin<Unit> Stated(MaterialBaking baking, Seq<TextureLease> supplied = default, IMTLCommandBuffer? command = null)
        => (baking.Planes.Head.Map(static plane => plane.Texture) | baking.Rows.Map(static rows => rows.Texture))
            .ToFin(Fault.Of(ImagingReason.NoSamples, nameof(MaterialBaking.Planes)))
            .Bind(target => Called((program, error) => {
                material_plane[] planes = [.. baking.Planes.Map(static plane => new material_plane {
                    texture = (void*)(nint)plane.Texture.Handle, property = plane.Property, least = plane.Least, most = plane.Most,
                })];
                Relief_relaxation relaxation = baking.Passes.Relaxation.IfNone(default(Relief_relaxation));
                Relief_exposure exposure = baking.Passes.Exposure.IfNone(default(Relief_exposure));
                Relief_weathering weathering = baking.Passes.Weathering.IfNone(default(Relief_weathering));
                material_wash wash = baking.Passes.Wash.IfNone(default(material_wash));
                material_grouping grouping = baking.Passes.Grouping.IfNone(default(material_grouping));
                material_outline outline = baking.Passes.Outline.Map(static held => held.Outline with { mask = (void*)(nint)held.Mask.Handle }).IfNone(default(material_outline));
                fixed (material_plane* first = planes) {
                    material_bake bake = new() {
                        domain = new() {
                            placement = baking.Placement with { texel = (float)baking.Pitch.Meters },
                            positions = Pointer(baking.Atlas.Map(static atlas => atlas.Positions)),
                            charts = Pointer(baking.Atlas.Bind(static atlas => atlas.Charts)),
                            width = baking.Source.Map(static extent => (uint)extent.Width).IfNone(() => checked((uint)target.Width * uint.Max(1u, baking.Reduction))),
                            height = baking.Source.Map(static extent => (uint)extent.Height).IfNone(() => checked((uint)target.Height * uint.Max(1u, baking.Reduction))),
                            across = baking.Edges.Across.Code,
                            down = baking.Edges.Down.Code,
                            overlap = (float)baking.Overlap.Meters,
                            feather = (float)baking.Feather.Meters,
                            padding = baking.Atlas.Map(static atlas => atlas.Gutter).IfNone(0u),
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
                                mesh = Pointer(baking.Given.Mesh),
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
                        pace = baking.Pace.Parameters,
                        first = baking.First,
                        reduction = baking.Reduction,
                    };
                    material_status status = command switch {
                        { } buffer => MaterialLibrary.Table->program_encode(program, (void*)(nint)buffer.Handle, &bake, error),
                        null => MaterialLibrary.Table->program_bake(program, &bake, error),
                    };
                    GC.KeepAlive(command);
                    GC.KeepAlive(baking);
                    return status;
                }
            }, (target.Width, target.Height, baking.Planes.Map(static plane => plane.Property)), supplied, command));

    private static void* Pointer(Option<IMTLTexture> texture) => (void*)texture.Map(static held => (nint)held.Handle).IfNone(0);

    // --- [SAMPLING]

    public IO<ImmutableArray<Vector4>> Sample(material_property property, ReadOnlyMemory<Vector3> metersInMaterial, UnitsNet.Length footprint)
        => IO.lift(() => {
            Vector4[] values = new Vector4[metersInMaterial.Length];
            return Called((program, error) => {
                fixed (Vector3* points = metersInMaterial.Span)
                fixed (Vector4* sampled = values)
                    return MaterialLibrary.Table->program_sample(program, points, (nuint)values.Length, (float)footprint.Meters, property, sampled, error);
            }, property).Map(_ => ImmutableCollectionsMarshal.AsImmutableArray(values));
        });
}
