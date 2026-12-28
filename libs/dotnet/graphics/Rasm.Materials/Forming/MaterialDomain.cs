using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Texels of an object unwrapped onto a plane. It owns its textures. A raster planned from it keeps them for as long as it lives")]
public sealed record MaterialAtlas(
    [property: Description("Points in meters, with coverage in alpha. An alpha below 0 past the border of a chart gives the point the surface goes on at, so both sides of a seam agree")]
    SurfaceTexture Positions,
    [property: Description("Width of one texel on the object")] UnitsNet.Length Pitch) : IDisposable {
    private const uint Reach = 8u;

    [Description("Integer texture numbering the chart each texel lies in or past the border of. The top bit is set where the picture of a chart lies mirrored over the surface, seen from outside, and tells which side is out. Turn it over for positions of a body whose placement mirrors. Omit where all texels join and none is mirrored")]
    public Option<SurfaceTexture> Charts { get; init; }

    [Description("Integer texture naming the material of each texel, and the one to form. Omit to form every covered texel")]
    public Option<(SurfaceTexture Names, uint Slot)> Slots { get; init; }

    [Description("Where the surface goes on past the border of each chart, by the rows a MeshAtlas continues with. The water of a storm runs on there with all it carries. Omit to end it at the border")]
    public ReadOnlyMemory<imaging_continuation> Continuations { get; init; }

    public Option<string> UvMap { get; init; }

    [Description("Texels each chart extends past its edge")]
    public uint Padding { get; init; } = Reach;

    [Description("Lays a texture over a mesh by its texture coordinates. Where charts meet at a seam each holds the surface the other goes on with, so a pattern crosses it unbroken")]
    public static IO<MaterialAtlas> Of(MaterialLibrary library, MeshBody mesh, PixelExtent extent, uint padding = Reach)
        => (from pinned in use(IO.lift(mesh.Pin))
            from atlas in MaterialLibrary.Apart(_ => Laid(library, pinned.Body, new mesh_raster { slot = uint.MaxValue, width = (uint)extent.Width, height = (uint)extent.Height, reach = padding }))
            select atlas).Bracket();

    private static unsafe Fin<MaterialAtlas> Laid(MaterialLibrary library, mesh_body body, mesh_raster raster)
        => library.Called((native, error) => {
            (mesh_body stated, mesh_raster over) = (body, raster);
            material_atlas* made = null;
            return (library.Table->atlas_create(native, &stated, &over, &made, error), (nint)made);
        }, nameof(MeshBody)).Bind(made => {
            try {
                material_domain domain = library.Table->atlas_domain_read((material_atlas*)made);
                return from positions in library.Taken(domain.positions)
                       from charts in library.Taken(domain.charts)
                       select new MaterialAtlas(positions, UnitsNet.Length.FromMeters(domain.placement.texel)) {
                           Charts = Some(charts), Padding = domain.padding,
                           Continuations = new ReadOnlySpan<imaging_continuation>(domain.continuations, checked((int)domain.continuation_count)).ToArray(),
                       };
            } finally {
                library.Table->atlas_destroy((material_atlas*)made);
            }
        });

    internal Seq<SurfaceTexture> Textures => Positions.Cons(Charts.ToSeq() + Slots.Map(static slots => slots.Names).ToSeq());

    public void Dispose() => ignore(Textures.Iter(static texture => texture.Dispose()));
}

[Description("Map of what is known of a surface before it forms. Every stage and field reads it as it reads what a stage left. A height starts the relief, and a normal map with y up is turned into one where no height is given")]
public sealed record MaterialSupply(SurfaceTexture Texture,
    [property: Description("What each channel holds, of properties the surface record stores. Normals and regions come alone, whole and as they are, a region in whole numbers")]
    params Seq<TextureLane> Lanes) {
    [Description("Radius a convexity was measured within. Omit for one of no size. Of several, a stage reads the first as wide as it asks for, else the widest")]
    public Option<UnitsNet.Length> Radius { get; init; }

    [Description("Finished for the surface as it will be, in place of measuring it. Object for the object alone, whose sky and convexity are joined with those of the relief")]
    public material_supply_basis Basis { get; init; }

    public MaterialSupply(SurfaceTexture texture, material_property property) : this(texture, MaterialPlane.Every(property)) { }

    [Description("What was measured on an object, in a texture that holds its values")]
    public MaterialSupply(SurfaceTexture texture, MeasuredPlane plane) : this(texture, plane.Property)
        => (Radius, Basis) = (Some(UnitsNet.Length.FromMeters(plane.Radius)), material_supply_basis.@object);

    internal unsafe material_supply Parameters(MaterialLibrary library, PinnedMemory pins) {
        material_supply supply = new() {
            texture = library.Address(Texture, pins), radius = (float)Radius.IfNone(UnitsNet.Length.Zero).Meters, basis = Basis,
            lane_count = Lanes.IsEmpty ? uint.MaxValue : (uint)Lanes.Count,
        };
        MaterialPlane.Code(Lanes, supply.lanes);
        return supply;
    }
}

[Description("Unit the caller drew, as a slab, a cobble or a letter")]
public sealed record DrawnUnit(
    [property: Description("Outline on the face with the holes in it, in meters of the material with y up. It may touch another unit and never overlap it")] VectorPath Outline) {
    [Description("Number everything the unit draws starts from. Omit for its place among the units, counted from 1")]
    public Option<uint> Element { get; init; }

    public Option<LayoutPlace> Place { get; init; }

    [Description("What a finish or a kiln looks for, as LayoutEntry.Of(\"shaded\") for a piece dipped in hot sand")]
    public Option<LayoutEntry> Kind { get; init; }

    [Description("What it is made of, as the wood of a piece in a marquetry: LayoutEntry.Of(\"satinwood\")")]
    public Option<LayoutEntry> Lot { get; init; }

    [Description("Place in its batch, as from the bottom of a kiln at -0.5 to its top at 0.5")]
    public double Standing { get; init; }

    [Description("Distance its face stands out from the wall, below 0 where it is set back")]
    public UnitsNet.Length Projection { get; init; } = UnitsNet.Length.Zero;

    [Description("Middle, direction and sides in meters of the whole unit it was cut from. Omit to take them from the area of the outline")]
    public Option<(Complex Middle, Complex Along, (double Length, double Height, double Depth) Size)> Whole { get; init; }

    [Description("The unit a wall was found to hold, to be formed as it is or after an edit of its outline. A path cannot say which side was sawn, so each side counts as molded")]
    public static DrawnUnit Of(MaterialPiece piece) => new(VectorPath.Of(piece.Outline)) {
        Element = piece.Element, Place = piece.Place, Kind = piece.Kind, Lot = piece.Lot, Standing = piece.Standing,
        Projection = UnitsNet.Length.FromMeters(piece.Projection), Whole = (piece.Middle, piece.Along, piece.Size),
    };

    internal material_set_unit Parameters(int index) {
        (Complex middle, Complex along, (double Length, double Height, double Depth) size) = Whole.IfNone((Complex.Zero, Complex.Zero, (0d, 0d, 0d)));
        LayoutPlace place = Place.IfNone(default(LayoutPlace));
        material_set_unit unit = new() {
            middle = new((float)middle.Real, (float)middle.Imaginary), along = new((float)along.Real, (float)along.Imaginary),
            size = new((float)size.Length, (float)size.Height), depth = (float)size.Depth, standing = (float)Standing,
            projection = (float)Projection.Meters, element = Element.IfNone((uint)index + 1u),
            kind = Kind.Map(static kind => kind.Number).IfNone(0u), lot = Lot.Map(static lot => lot.Number).IfNone(0u),
        };
        (unit.address[0], unit.address[1], unit.address[2]) = (place.Along, place.Course, place.Leaf);
        return unit;
    }
}

[Description("Units the caller drew, which every stage takes as units of its own")]
public closed record GivenOutline {
    [Description("Picture of the units, covered inside each")]
    public sealed record Mask(SurfaceTexture Texture) : GivenOutline {
        public uint Channel { get; init; }

        [Description("Coverage at the edge of a unit")]
        public float Level { get; init; } = 0.5f;

        [Description("Joins texels that touch at a corner alone")]
        public bool Diagonal { get; init; }

        [Description("Most units. Omit for one in every 16 texels")]
        public Option<uint> Capacity { get; init; }
    }

    [Description("Outlines of the units, whose edges stay exact at any size")]
    public sealed record Drawing(params Seq<DrawnUnit> Units) : GivenOutline {
        public VectorFillRule Rule { get; init; }

        [Description("Most an edge may leave its curve by. Omit for the finest a drawing holds")]
        public Option<UnitsNet.Length> Flatness { get; init; }

        [Description("Words of its pieces that nothing in the design looks for. A piece so named shows what the design lays where no name fits")]
        public Seq<string> Unmatched { get; private init; }

        [Description("""
            Pieces named as a drawing or its layers name them: what each is made of, then what a finish looks for, as satinwood and shaded. One word stands for both, and case and spaces do not count.
            What lies inside follows the even-odd rule. Each is cut from a place of its own in the stock, as far from the others as the whole is wide, and another seed cuts them elsewhere
            """)]
        public static Drawing Of(MaterialDesign design, Seq<(VectorPath Outline, Seq<string> Words)> pieces, uint seed = 0u) {
            Seq<string> names = design.Names;
            FrozenDictionary<string, Option<string>> known = pieces.Bind(static piece => piece.Words).Distinct().ToFrozenDictionary(identity,
                word => names.Find(name => string.Compare(name, word, CultureInfo.InvariantCulture, CompareOptions.IgnoreCase | CompareOptions.IgnoreSymbols) is 0));
            Vector3 spread = new VectorPath(pieces.Bind(static piece => piece.Outline.Subpaths).Strict()).Bounds.Map(static box => new Vector3((float)box.Size.X, (float)box.Size.Y, 0f)).IfNone(Vector3.Zero);
            return new Drawing(pieces.Map(piece => new DrawnUnit(piece.Outline) { Lot = piece.Words.Head.Map(Entry), Kind = piece.Words.Last.Map(Entry) }).Strict()) {
                Rule = VectorFillRule.EvenOdd, Stock = new Region_stock { spread = spread, seed = seed }, Unmatched = toSeq(known).Filter(static word => word.Value.IsNone).Map(static word => word.Key).Strict(),
            };

            LayoutEntry Entry(string word) => LayoutEntry.Of(known[word].IfNone(word));
        }

        internal unsafe material_drawing* Parameters(PinnedMemory pins) {
            VectorOutlines outlines = new();
            ignore(Units.Iter(unit => ignore(outlines.Add(unit.Outline))));
            return pins.Of<material_drawing>(new[] {
                new material_drawing {
                    paths = pins.Of<vector_paths>(new[] {
                        new vector_paths {
                            paths = pins.Of<vector_path>(outlines.Paths.ToArray()), path_count = (nuint)outlines.Paths.Count,
                            verbs = pins.Of<vector_verb>(outlines.Verbs.ToArray()), verb_count = (nuint)outlines.Verbs.Count,
                            points = pins.Of<Vector2>(outlines.Points.ToArray()), point_count = (nuint)outlines.Points.Count,
                            weights = pins.Of<float>(outlines.Weights.ToArray()), weight_count = (nuint)outlines.Weights.Count,
                        },
                    }),
                    units = pins.Of<material_set_unit>(Units.Map(static (unit, index) => unit.Parameters(index)).ToArray()),
                    rule = Rule.Code, flatness = (float)Flatness.IfNone(UnitsNet.Length.Zero).Meters,
                },
            });
        }
    }

    [Description("Where in the raw block each unit is cut from, and how it is laid")]
    public Region_stock Stock { get; init; }

    internal unsafe material_outline Parameters(MaterialLibrary library, PinnedMemory pins)
        => this switch {
            Mask mask => new() {
                mask = library.Address(mask.Texture, pins), channel = mask.Channel, level = mask.Level, diagonal = mask.Diagonal ? 1u : 0u, capacity = mask.Capacity.IfNone(0u), stock = Stock,
            },
            Drawing drawing => new() { drawing = drawing.Parameters(pins), stock = Stock },
        };
}

[Description("What is known of a surface before it forms, what weathers it, and how the rest is measured. Every map spans the domain, at a size of its own")]
public sealed record MaterialSurroundings {
    [Description("At most 32")]
    public Seq<MaterialSupply> Supplies { get; init; }

    // --- [WEATHERING]

    [Description("Erosion and deposition. Omit for a sheltered surface")]
    public Option<Relief_erosion> Erosion { get; init; }

    [Description("Bed, loose matter and water in meters, in place of eroding the surface")]
    public Option<SurfaceTexture> Ground { get; init; }

    [Description("Direction and amount of the water leaving each texel, in place of what erosion finds")]
    public Option<SurfaceTexture> Runoff { get; init; }

    [Description("Factor on the rain that erodes in red, and one on the matter that falls in green. Omit for the rain the surface holds, as a supply of it says or an eave leaves it, and all of that matter")]
    public Option<SurfaceTexture> Rainfall { get; init; }

    [Description("Hardness by which the bed resists erosion, Mohs over 10. Omit for that of the surface")]
    public Option<SurfaceTexture> Hardness { get; init; }

    [Description("Matter that water carries down the relief")]
    public Option<material_wash> Wash { get; init; }

    // --- [MEASURES]

    [Description("Search for the sky. Omit for the usual one, made where something reads the sky")]
    public Option<Relief_sky_view> SkyView { get; init; }

    [Description("Size of the finest convexity measured. Omit for the usual one, a 1,024th of the shorter side")]
    public Option<UnitsNet.Length> Finest { get; init; }

    [Description("Passes over the heights found from a map of normals. Omit for the usual 8")]
    public Option<Relief_relaxation> Relaxation { get; init; }

    [Description("Areas that become regions")]
    public Option<material_grouping> Grouping { get; init; }

    [Description("Drawn units, which every stage takes as units of its own")]
    public Option<GivenOutline> Outline { get; init; }

    internal Seq<SurfaceTexture> Textures
        => Supplies.Map(static supply => supply.Texture)
            + Seq(Ground, Runoff, Rainfall, Hardness, Outline.Bind(static outline => outline is GivenOutline.Mask mask ? Some(mask.Texture) : None)).Somes();

    internal unsafe material_environment Parameters(MaterialLibrary library, PinnedMemory pins) {
        return new() {
            supplies = pins.Of<material_supply>(Supplies.Map(supply => supply.Parameters(library, pins)).ToArray()),
            supply_count = (nuint)Supplies.Count,
            passes = new() {
                relaxation = Pinned(Relaxation),
                exposure = Pinned(SkyView),
                weathering = Pinned(Erosion),
                wash = Pinned(Wash),
                grouping = Pinned(Grouping),
                outline = Pinned(Outline.Map(held => held.Parameters(library, pins))),
                ground = library.Address(Ground, pins),
                runoff = library.Address(Runoff, pins),
                rainfall = library.Address(Rainfall, pins),
                hardness = library.Address(Hardness, pins),
                finest = (float)Finest.IfNone(UnitsNet.Length.Zero).Meters,
            },
        };

        T* Pinned<T>(Option<T> stated) where T : unmanaged => (T*)stated.Map(value => (nint)pins.Of<T>(new[] { value })).IfNone(0);
    }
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

    [Description("Every texture it reads, which whatever is planned from it keeps")]
    internal Seq<SurfaceTexture> Textures => (this is Object { Atlas: var atlas } ? atlas.Textures : []) + Surroundings.Textures;

    internal unsafe material_domain Parameters(MaterialProgram program, PinnedMemory pins) {
        material_domain stated = this switch {
            Tile tile => Closed(tile, program.Domain(tile.Width.IfNone(UnitsNet.Length.Zero), tile.Extent)),
            Object { Atlas: var atlas } => new() {
                placement = new() { texel = (float)atlas.Pitch.Meters },
                positions = program.Library.Address(atlas.Positions, pins), charts = program.Library.Address(atlas.Charts, pins),
                slots = program.Library.Address(atlas.Slots.Map(static slots => slots.Names), pins), slot = atlas.Slots.Map(static slots => slots.Slot).IfNone(0u),
                continuations = pins.Of(atlas.Continuations), continuation_count = (nuint)atlas.Continuations.Length,
                width = (uint)atlas.Positions.Extent.Width, height = (uint)atlas.Positions.Extent.Height,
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
