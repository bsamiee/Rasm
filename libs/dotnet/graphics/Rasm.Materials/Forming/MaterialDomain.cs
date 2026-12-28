using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Geometry;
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

    [Description("Where the surface goes on past the border of each chart, by the rows a MeshAtlas continues with. The water of a storm runs on there with all it carries. Refused without Charts. Omit to end it at the border")]
    public ReadOnlyMemory<imaging_continuation> Continuations { get; init; }

    public Option<string> UvMap { get; init; }

    [Description("Texels each chart extends past its edge")]
    public uint Padding { get; init; } = Reach;

    [Description("Lays a texture over a mesh by its texture coordinates. Where charts meet at a seam each holds the surface the other goes on with, so a pattern crosses it unbroken")]
    public static IO<MaterialAtlas> Of(MaterialLibrary library, MeshBody mesh, PixelExtent extent, uint padding = Reach)
        => use(IO.lift(mesh.Pin)).Bind(pinned => MaterialLibrary.Apart(_ => Laid(library, pinned.Body,
            new mesh_raster { slot = uint.MaxValue, width = (uint)extent.Width, height = (uint)extent.Height, reach = padding }))).Bracket();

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

[Description("""
    Map of what is known of a surface. Every stage and field reads it as it reads what a stage left. Where it holds no number, or 0 for a name, nothing is known.
    Of two for one property and radius the later lies over the earlier. A storm run elsewhere is the finished height, loose, water, washed and runoff it left
    """)]
public sealed record MaterialSupply(SurfaceTexture Texture,
    [property: Description("What each channel holds, of properties the surface record stores. A lane of coverage is the share of the place the others hold on. A normal map with y up comes alone, and gives the relief where no height does. A region, an element or another name is a whole number")]
    params Seq<TextureLane> Lanes) {
    [Description("Radius a convexity or a sky was measured within. Omit for one of no size. A stage that asks for a size between two reads between them, and past the last it reads the last")]
    public Option<UnitsNet.Length> Radius { get; init; }

    [Description("Finished for the surface as its maker leaves it, in place of measuring it: a scanned color lies on what the stages laid, and a height is the face itself. Object for the object alone, from which the first stage goes on: a height starts the relief, and its sky and convexity are joined with those of the relief")]
    public MaterialSupplyBasis Basis { get; init; }

    public MaterialSupply(SurfaceTexture texture, MaterialProperty property) : this(texture, MaterialPlane.Every(property)) { }

    [Description("What was measured on an object, in a texture that holds its values")]
    public MaterialSupply(SurfaceTexture texture, MeasuredPlane plane) : this(texture, plane.Property)
        => (Radius, Basis) = (Some(UnitsNet.Length.FromMeters(plane.Radius)), MaterialSupplyBasis.Object);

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

    [Description("Apply placement tolerance and firing shrinkage to the drawing and find the unit across each joint")]
    public bool Unfired { get; init; }

    [Description("What a finish or a kiln looks for, as LayoutEntry.Of(\"shaded\") for a piece dipped in hot sand")]
    public Option<LayoutEntry> Kind { get; init; }

    [Description("What it is made of, as the wood of a piece in a marquetry: LayoutEntry.Of(\"satinwood\")")]
    public Option<LayoutEntry> Lot { get; init; }

    [Description("Place in its batch, as from the bottom of a kiln at -0.5 to its top at 0.5")]
    public double Standing { get; init; }

    [Description("Distance its face stands out from the wall, below 0 where it is set back")]
    public UnitsNet.Length Projection { get; init; } = UnitsNet.Length.Zero;

    [Description("Meters each side extends outward at the back from its place at the face, negative where it draws in. Left to right follows Along, foot to head a quarter turn counterclockwise")]
    public (double Left, double Right, double Foot, double Head) Splay { get; init; }

    [Description("Middle, direction and sides in meters of the whole unit it was cut from. Omit to take them from the area of the outline")]
    public Option<(Complex Middle, Complex Along, (double Length, double Height, double Depth) Size)> Whole { get; init; }

    [Description("The unit a wall was found to hold, to be formed as it is or after an edit of its outline. A path cannot say which side was sawn, so each side counts as molded")]
    public static DrawnUnit Of(MaterialPiece piece) => new(VectorPath.Of(piece.Outline)) {
        Element = piece.Element, Place = piece.Place, Kind = piece.Kind, Lot = piece.Lot, Standing = piece.Standing,
        Projection = UnitsNet.Length.FromMeters(piece.Projection), Splay = piece.Splay, Whole = (piece.Middle, piece.Along, piece.Size),
    };

    internal material_set_unit Parameters(int index) {
        (Complex middle, Complex along, (double Length, double Height, double Depth) size) = Whole.IfNone((Complex.Zero, Complex.Zero, (0d, 0d, 0d)));
        LayoutPlace place = Place.IfNone(default(LayoutPlace));
        material_set_unit unit = new() {
            middle = new((float)middle.Real, (float)middle.Imaginary), along = new((float)along.Real, (float)along.Imaginary),
            size = new((float)size.Length, (float)size.Height), depth = (float)size.Depth, standing = (float)Standing,
            unfired = Unfired ? 1u : 0u, projection = (float)Projection.Meters, element = Element.IfNone((uint)index + 1u), zone = place.Zone,
            splay = new((float)Splay.Left, (float)Splay.Right, (float)Splay.Foot, (float)Splay.Head),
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
            static SortKey KeyOf(string name) => CultureInfo.InvariantCulture.CompareInfo.GetSortKey(name, CompareOptions.IgnoreCase | CompareOptions.IgnoreSymbols);
            FrozenDictionary<SortKey, string> names = design.Names.DistinctBy(KeyOf).ToFrozenDictionary(KeyOf);
            FrozenDictionary<string, Option<string>> known = pieces.Bind(static piece => piece.Words).Distinct().ToFrozenDictionary(identity,
                word => names.TryGetValue(KeyOf(word), out string? name) ? Some(name) : Option<string>.None);
            Vector3 spread = Around(pieces.Map(static piece => piece.Outline)).Map(static box => new Vector3((float)box.Size.X, (float)box.Size.Y, 0f)).IfNone(Vector3.Zero);
            return new Drawing(pieces.Map(piece => new DrawnUnit(piece.Outline) { Lot = piece.Words.Head.Map(Entry), Kind = piece.Words.Last.Map(Entry) }).Strict()) {
                Rule = VectorFillRule.EvenOdd, Stock = new RegionStock { SpreadMeters = spread, Seed = seed }, Unmatched = toSeq(known).Filter(static word => word.Value.IsNone).Map(static word => word.Key).Strict(),
            };

            LayoutEntry Entry(string word) => LayoutEntry.Of(known[word].IfNone(word));
        }

        [Description("A tile the drawing fills, at its size and ending at its edges, with so many texels along the longer side")]
        public Fin<MaterialDomain.Tile> Tile(int texels)
            => from box in Around(Units.Map(static unit => unit.Outline)).ToFin(Fault.Of(MaterialReason.Invalid, nameof(Units)))
               let texel = double.Max(box.Size.X, box.Size.Y) / texels
               from extent in PixelExtent.Validated((int)double.Round(box.Size.X / texel, MidpointRounding.ToEven), (int)double.Round(box.Size.Y / texel, MidpointRounding.ToEven))
               select new MaterialDomain.Tile(extent) {
                   Width = UnitsNet.Length.FromMeters(texel * extent.Width), Edges = (WrapMode.Clamp, WrapMode.Clamp), OriginMeters = new Vector3((float)box.Min.X, (float)-box.Max.Y, 0f),
                   Surroundings = new() { Outline = this },
               };

        private static Option<Bounds> Around(Seq<VectorPath> outlines) => new VectorPath(outlines.Bind(static outline => outline.Subpaths).Strict()).Bounds;

        internal unsafe material_drawing* Parameters(PinnedMemory pins) {
            (vector_path[] paths, VectorVerb[] verbs, Vector2[] points, float[] weights) = VectorDrawing.Outlines(Units.Map(static unit => unit.Outline));
            return pins.Of<material_drawing>(new[] {
                new material_drawing {
                    paths = pins.Of<vector_paths>(new[] {
                        new vector_paths {
                            paths = pins.Of<vector_path>(paths), path_count = (nuint)paths.Length, verbs = pins.Of<VectorVerb>(verbs), verb_count = (nuint)verbs.Length,
                            points = pins.Of<Vector2>(points), point_count = (nuint)points.Length, weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length,
                        },
                    }),
                    units = pins.Of<material_set_unit>(Units.Map(static (unit, index) => unit.Parameters(index)).ToArray()),
                    rule = Rule, flatness = (float)Flatness.IfNone(UnitsNet.Length.Zero).Meters,
                },
            });
        }
    }

    [Description("Where in the raw block each unit is cut from, and how it is laid")]
    public RegionStock Stock { get; init; } = new();

    internal unsafe material_outline Parameters(MaterialLibrary library, PinnedMemory pins)
        => this switch {
            Mask mask => new() {
                mask = library.Address(mask.Texture, pins), channel = mask.Channel, level = mask.Level, diagonal = mask.Diagonal ? 1u : 0u, capacity = mask.Capacity.IfNone(0u), stock = Stock.Parameters(),
            },
            Drawing drawing => new() { drawing = drawing.Parameters(pins), stock = Stock.Parameters() },
        };
}

[Description("Matter that water carries down the relief, as rust or dirt. Fields and stages read it as what washed over a place")]
public sealed record MaterialWash(
    [property: Description("What it carries off, as oxide or deposit")] MaterialProperty Property, ReliefMeasure.Downhill Way,
    [property: Description("Path covered where the way has length 1, below 0 to carry uphill")] UnitsNet.Length Distance) {
    private const float Unlimited = 1e6f;

    [Description("Which number of the property, from 0")]
    public int Lane { get; init; }

    [Description("Turn from the way. A quarter turn follows the contours")]
    public UnitsNet.Angle Turn { get; init; }

    [Description("Distance over which the load falls to 1/e. Omit for one that loses nothing")]
    public Option<UnitsNet.Length> Decay { get; init; }

    [Description("Samples along the path. Omit for the usual count")]
    public Option<int> Steps { get; init; }

    [Description("Takes the highest value on the path, or the lowest. Omit for the mean")]
    public Option<bool> Highest { get; init; }

    internal material_wash Parameters => new() {
        property = Property, lane = (uint)Lane,
        slope = Way.Parameters(),
        path = new() {
            angle = (float)Turn.Radians, distance = (float)Distance.Meters, decay = Decay.Map(static held => (float)held.Meters).IfNone(Unlimited), steps = (uint)Steps.IfNone(0),
            carried = Highest.Map(static highest => highest ? imaging_transport.highest : imaging_transport.lowest).IfNone(imaging_transport.average),
        },
    };
}

[Description("What is known of a surface before it forms, what weathers it, and how the rest is measured. Every map spans the domain, at a size of its own")]
public sealed record MaterialSurroundings {
    [Description("At most 32")]
    public Seq<MaterialSupply> Supplies { get; init; }

    // --- [WEATHERING]

    [Description("Erosion and deposition. Omit for a sheltered surface")]
    public Option<ReliefErosion> Erosion { get; init; }

    [Description("Matter that water carries down the relief")]
    public Option<MaterialWash> Wash { get; init; }

    // --- [MEASURES]

    [Description("Search for the sky, with a radius of 0 for a sixteenth of the width the design shows itself at. Omit for the usual one, made where something reads the sky")]
    public Option<ReliefMeasure.Sky> SkyView { get; init; }

    [Description("Size of the finest convexity measured. Omit for the usual one, a 1,024th of the shorter side")]
    public Option<UnitsNet.Length> Finest { get; init; }

    [Description("Cycles that settle the heights found from a map of normals, up to 32, and 0 for what its slopes add up to. Omit for the usual 2")]
    public Option<int> HeightCycles { get; init; }

    [Description("Areas that become regions: a property of the surface, and what makes one region of it. The channel is a lane of that property")]
    public Option<(MaterialProperty Property, RegionRule Rule)> Grouping { get; init; }

    [Description("Drawn units, which every stage takes as units of its own")]
    public Option<GivenOutline> Outline { get; init; }

    internal Seq<SurfaceTexture> Textures
        => Supplies.Map(static supply => supply.Texture)
            + Outline.Bind(static outline => outline is GivenOutline.Mask mask ? Some(mask.Texture) : None).ToSeq();

    internal unsafe material_environment Parameters(MaterialLibrary library, PinnedMemory pins) {
        return new() {
            supplies = pins.Of<material_supply>(Supplies.Map(supply => supply.Parameters(library, pins)).ToArray()),
            supply_count = (nuint)Supplies.Count,
            passes = new() {
                cycles = Pinned(HeightCycles.Map(static count => (uint)count)),
                exposure = Pinned(SkyView.Map(static sky => sky.Parameters())),
                weathering = Pinned(Erosion.Map(static storms => storms.Parameters())),
                wash = Pinned(Wash.Map(static wash => wash.Parameters)),
                grouping = Pinned(Grouping.Map(static held => new material_grouping {
                    property = held.Property, lane = (uint)held.Rule.Channel, low = held.Rule.Levels.Low, high = held.Rule.Levels.High, step = float.IsFinite(held.Rule.Step) ? held.Rule.Step : 0f,
                    diagonal = held.Rule.Diagonal ? 1u : 0u, capacity = (uint)held.Rule.Capacity.IfNone(0),
                })),
                outline = Pinned(Outline.Map(held => held.Parameters(library, pins))),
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
                across = WrapMode.Clamp, down = WrapMode.Clamp, padding = atlas.Padding,
            },
        };
        return stated with { placement = stated.placement with { origin = OriginMeters, turn = Turn } };

        static material_domain Closed(Tile tile, material_domain shown) => shown with {
            across = tile.Edges.Across,
            down = tile.Edges.Down,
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
