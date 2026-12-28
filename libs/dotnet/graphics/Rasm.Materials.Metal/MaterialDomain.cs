using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Numbers a host gives a surface. Every draw of its stages starts from them, so two walls of one design differ. All 0 leaves the design as it is alone")]
public readonly record struct SurfaceIdentity(uint Object, uint Instance = 0u, uint Face = 0u);

[Description("What belongs to a surface and not to its design. A bake, a scene and a list of units that take the same one lay the same units")]
public sealed record MaterialInstance(SurfaceIdentity Identity = default) {
    [Description("Walls on which the units stand as they were set out, each known by the number of its object. One alone serves every object")]
    public Seq<LayoutWall> Walls { get; init; }

    [Description("Strokes painted on this surface, by the name of the field of the design that reads them. One the design has no such field for shows nowhere")]
    public HashMap<string, Seq<field_waypoint>> Strokes { get; init; }

    public static MaterialInstance Of(LayoutWall wall) => new(new SurfaceIdentity(wall.Object)) { Walls = [wall] };

    internal unsafe material_instance* Parameters(MaterialDesign.Held design, PinnedMemory pins) {
        material_unit_object* walls = pins.Of<material_unit_object>(Walls.Map(wall => wall.Parameters(pins)).ToArray());
        material_node[] given = [
            .. (Walls.IsEmpty ? [] : design.Steps).Bind(step => Supplied(design.Library.Listing, step.Stage, step.Place)).Map(place => new material_node {
                place = pins.Text(place), stage = pins.Text(nameof(material_unit_object)), record = walls, size = (nuint)(Walls.Count * sizeof(material_unit_object)),
            }),
            .. design.Fields.Choose(field => from name in field.Name
                                             from points in Strokes.Find(name)
                                             from stroke in field.Record<field_stroke>()
                                             select Painted(field.Place, stroke, points)),
        ];
        return pins.Of<material_instance>(new[] {
            new material_instance {
                given = pins.Of<material_node>(given), given_count = (nuint)given.Length, @object = Identity.Object, instance = Identity.Instance, face = Identity.Face,
            },
        });

        material_node Painted(string place, field_stroke stroke, Seq<field_waypoint> points) => new() {
            place = pins.Text(place), stage = pins.Text(nameof(field_stroke)), size = (nuint)sizeof(field_stroke),
            record = pins.Of<field_stroke>(new[] { stroke with { waypoints = new() { first = pins.Of<field_waypoint>(points.ToArray()), count = (uint)points.Count } } }),
        };
    }

    [Description("Lists of a record that take what belongs to an object")]
    private static Seq<string> Supplied(MaterialListing listing, MaterialRecord record, string place)
        => record.Parameters.Bind(parameter => parameter switch {
            MaterialParameter.Rows { Record: nameof(material_unit_object) } => Seq($"{place}.{parameter.Name}"),
            MaterialParameter.Part { Count.IsNone: true } part => listing.Record(part.Record).ToSeq().Bind(inner => Supplied(listing, inner, $"{place}.{part.Name}")),
            _ => Seq<string>(),
        }).Strict();
}

[Description("Texels of an object unwrapped onto a plane")]
public sealed record MaterialAtlas(
    [property: Description("Points in meters, with coverage in alpha. An alpha below 0 past the border of a chart gives the point the surface goes on at, so both sides of a seam agree")]
    IMTLTexture Positions,
    [property: Description("Width of one texel on the object")] UnitsNet.Length Pitch) {
    [Description("Integer texture naming the chart of each texel. Omit where all texels join")]
    public Option<IMTLTexture> Charts { get; init; }

    [Description("Integer texture naming the material of each texel, and the one to form. Omit to form every covered texel")]
    public Option<(IMTLTexture Names, uint Slot)> Slots { get; init; }

    public Option<string> UvMap { get; init; }

    [Description("Texels each chart extends past its edge")]
    public uint Padding { get; init; } = 8u;
}

[Description("Heights the first stage starts from")]
public closed record GivenRelief {
    [Description("Heights in meters")]
    public sealed record Heights(IMTLTexture Texture) : GivenRelief;

    [Description("Normal map with y up, from which the heights are found")]
    public sealed record Normals(IMTLTexture Texture) : GivenRelief {
        public Option<Relief_relaxation> Relaxation { get; init; }
    }
}

[Description("Picture of units the caller drew, as slabs, cobbles or letters, covered inside each")]
public sealed record GivenOutline(IMTLTexture Mask) {
    public uint Channel { get; init; }

    [Description("Coverage at the edge of a unit")]
    public float Level { get; init; } = 0.5f;

    [Description("Joins texels that touch at a corner alone")]
    public bool Diagonal { get; init; }

    [Description("Most units. Omit for one in every 16 texels")]
    public Option<uint> Capacity { get; init; }

    [Description("Where in the raw block each unit is cut from, and how it is laid")]
    public Region_stock Stock { get; init; }

    internal unsafe material_outline Parameters
        => new() { mask = (void*)(nint)Mask.Handle, channel = Channel, level = Level, diagonal = Diagonal ? 1u : 0u, capacity = Capacity.IfNone(0u), stock = Stock };
}

[Description("What stands around a surface before it forms: maps measured on the object, and how the rest is measured. Every map spans the domain, at a size of its own")]
public sealed record MaterialSurroundings {
    // --- [MAPS]

    public Option<GivenRelief> Relief { get; init; }

    [Description("Bent normal and sky visibility of the finished surface, in place of measuring them")]
    public Option<IMTLTexture> Sky { get; init; }

    [Description("Largest and smallest convexity of the finished surface in 1/m, in place of measuring them")]
    public Option<IMTLTexture> Curvature { get; init; }

    [Description("Largest and smallest convexity of the object alone in 1/m, and the open share of its sky. The relief the stages form is joined to them")]
    public Option<IMTLTexture> Mesh { get; init; }

    [Description("Bed, loose matter and water in meters")]
    public Option<IMTLTexture> Ground { get; init; }

    [Description("Direction and amount of the water leaving each texel")]
    public Option<IMTLTexture> Runoff { get; init; }

    [Description("Integer texture naming the region of each texel")]
    public Option<IMTLTexture> Regions { get; init; }

    [Description("Resistance to erosion from 0 to 1. Omit for a surface that wears freely")]
    public Option<IMTLTexture> Hardness { get; init; }

    [Description("Share of the rain and of the falling matter that reaches each texel. Omit for all of it")]
    public Option<IMTLTexture> Supply { get; init; }

    // --- [MEASURES]

    [Description("Search for the sky. Omit for the usual one, made where something reads the sky")]
    public Option<Relief_sky_view> SkyView { get; init; }

    [Description("Size of the finest convexity measured. Omit for the usual one, a 1,024th of the shorter side")]
    public Option<UnitsNet.Length> Finest { get; init; }

    [Description("Erosion and deposition. Omit for a sheltered surface")]
    public Option<Relief_erosion> Erosion { get; init; }

    [Description("Matter that water carries down the relief")]
    public Option<material_wash> Wash { get; init; }

    [Description("Areas that become regions")]
    public Option<material_grouping> Grouping { get; init; }

    [Description("Drawn units, which every stage takes as units of its own")]
    public Option<GivenOutline> Outline { get; init; }

    internal unsafe material_environment Parameters(PinnedMemory pins) {
        return new() {
            given = new() {
                relief = Pointer(Relief.Bind(static relief => relief is GivenRelief.Heights heights ? Some(heights.Texture) : None)),
                normals = Pointer(Relief.Bind(static relief => relief is GivenRelief.Normals normals ? Some(normals.Texture) : None)),
                sky = Pointer(Sky),
                curvature = Pointer(Curvature),
                ground = Pointer(Ground),
                runoff = Pointer(Runoff),
                regions = Pointer(Regions),
                hardness = Pointer(Hardness),
                supply = Pointer(Supply),
                mesh = Pointer(Mesh),
            },
            passes = new() {
                relaxation = Pinned(Relief.Bind(static relief => relief is GivenRelief.Normals normals ? normals.Relaxation : None)),
                exposure = Pinned(SkyView),
                weathering = Pinned(Erosion),
                wash = Pinned(Wash),
                grouping = Pinned(Grouping),
                outline = Pinned(Outline.Map(static held => held.Parameters)),
                finest = (float)Finest.IfNone(UnitsNet.Length.Zero).Meters,
            },
        };

        T* Pinned<T>(Option<T> stated) where T : unmanaged => (T*)stated.Map(value => (nint)pins.Of<T>(new[] { value })).IfNone(0);
    }

    internal static unsafe void* Pointer(Option<IMTLTexture> texture) => (void*)texture.Map(static held => (nint)held.Handle).IfNone(0);
}

[Description("Texels to form, where they lie in the material, and what surrounds them")]
public closed record MaterialDomain {
    [Description("Rectangle of the material. Its sides can differ and each edge can repeat or end")]
    public sealed record Tile(PixelExtent Extent) : MaterialDomain {
        [Description("Omit for the width at which the material shows itself")]
        public Option<UnitsNet.Length> Width { get; init; }

        public (WrapMode Across, WrapMode Down) Edges { get; init; } = (WrapMode.Periodic, WrapMode.Periodic);

        [Description("Distance over which a repeating tile may cut from one end of the surface to the other. Omit for an eighth of its shorter side")]
        public Option<UnitsNet.Length> Overlap { get; init; }

        [Description("Distance the surfaces blend over along that cut")]
        public Option<UnitsNet.Length> Feather { get; init; }

        [Description("Largest share by which a regular spacing may change to close the tile. A pattern past it keeps its spacing and the tile is cut there. Omit to let every pattern close")]
        public Option<float> Stretch { get; init; }
    }

    public sealed record Object(MaterialAtlas Atlas) : MaterialDomain;

    [Description("Point of the material under the first corner")]
    public Vector3 OriginMeters { get; init; }

    [Description("Rotation from the domain into the material")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    public MaterialInstance Instance { get; init; } = new();

    public MaterialSurroundings Surroundings { get; init; } = new();

    internal unsafe material_domain Parameters(Func<UnitsNet.Length, PixelExtent, material_domain> usual) {
        material_domain stated = this switch {
            Tile tile => Closed(tile, usual(tile.Width.IfNone(UnitsNet.Length.Zero), tile.Extent)),
            Object { Atlas: var atlas } => new() {
                placement = new() { texel = (float)atlas.Pitch.Meters },
                positions = (void*)(nint)atlas.Positions.Handle, charts = MaterialSurroundings.Pointer(atlas.Charts),
                slots = MaterialSurroundings.Pointer(atlas.Slots.Map(static slots => slots.Names)), slot = atlas.Slots.Map(static slots => slots.Slot).IfNone(0u),
                width = (uint)atlas.Positions.Width, height = (uint)atlas.Positions.Height,
                across = WrapMode.Clamp.Code, down = WrapMode.Clamp.Code, padding = atlas.Padding,
            },
        };
        return stated with { placement = stated.placement with { origin = OriginMeters, turn = Turn } };

        static material_domain Closed(Tile tile, material_domain shown) => shown with {
            across = tile.Edges.Across.Code,
            down = tile.Edges.Down.Code,
            overlap = tile.Overlap.Map(static overlap => (float)overlap.Meters).IfNone(shown.overlap),
            feather = tile.Feather.Map(static feather => (float)feather.Meters).IfNone(shown.feather),
            stretch = tile.Stretch.IfNone(shown.stretch),
        };
    }

    internal MapPlacement Placement(material_domain stated) => this switch {
        Tile tile => new MapPlacement.Tile(UnitsNet.Length.FromMeters((double)stated.placement.texel * stated.width)) { Edges = tile.Edges },
        Object { Atlas: var atlas } => new MapPlacement.Unwrapped(atlas.UvMap, atlas.Pitch),
    };
}
