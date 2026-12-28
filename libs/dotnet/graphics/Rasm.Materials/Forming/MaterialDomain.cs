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

public sealed record MaterialAtlas(
    SurfaceTexture Positions,
    UnitsNet.Length Pitch) : IDisposable {
    private const uint Reach = 8u;

    public Option<SurfaceTexture> Charts { get; init; }

    public Option<(SurfaceTexture Names, uint Slot)> Slots { get; init; }

    public ReadOnlyMemory<imaging_continuation> Continuations { get; init; }

    public Option<string> UvMap { get; init; }

    public uint Padding { get; init; } = Reach;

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

public sealed record MaterialSupply(SurfaceTexture Texture,
    params Seq<TextureLane> Lanes) {
    public Option<UnitsNet.Length> Radius { get; init; }

    public MaterialSupplyBasis Basis { get; init; }

    public MaterialSupply(SurfaceTexture texture, MaterialProperty property) : this(texture, MaterialPlane.Every(property)) { }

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

public sealed record DrawnUnit(
    VectorPath Outline) {
    public Option<uint> Element { get; init; }

    public Option<LayoutPlace> Place { get; init; }

    public bool Unfired { get; init; }

    public Option<LayoutEntry> Kind { get; init; }

    public Option<LayoutEntry> Lot { get; init; }

    public double Standing { get; init; }

    public UnitsNet.Length Projection { get; init; } = UnitsNet.Length.Zero;

    public (double Left, double Right, double Foot, double Head) Splay { get; init; }

    public Option<(Complex Middle, Complex Along, (double Length, double Height, double Depth) Size)> Whole { get; init; }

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

public closed record GivenOutline {
    public sealed record Mask(SurfaceTexture Texture) : GivenOutline {
        public uint Channel { get; init; }

        public float Level { get; init; } = 0.5f;

        public bool Diagonal { get; init; }

        public Option<uint> Capacity { get; init; }
    }

    public sealed record Drawing(params Seq<DrawnUnit> Units) : GivenOutline {
        public VectorFillRule Rule { get; init; }

        public Option<UnitsNet.Length> Flatness { get; init; }

        public Seq<string> Unmatched { get; private init; }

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

    public RegionStock Stock { get; init; } = new();

    internal unsafe material_outline Parameters(MaterialLibrary library, PinnedMemory pins)
        => this switch {
            Mask mask => new() {
                mask = library.Address(mask.Texture, pins), channel = mask.Channel, level = mask.Level, diagonal = mask.Diagonal ? 1u : 0u, capacity = mask.Capacity.IfNone(0u), stock = Stock.Parameters(),
            },
            Drawing drawing => new() { drawing = drawing.Parameters(pins), stock = Stock.Parameters() },
        };
}

public sealed record MaterialWash(
    MaterialProperty Property, ReliefMeasure.Downhill Way,
    UnitsNet.Length Distance) {
    private const float Unlimited = 1e6f;

    public int Lane { get; init; }

    public UnitsNet.Angle Turn { get; init; }

    public Option<UnitsNet.Length> Decay { get; init; }

    public Option<int> Steps { get; init; }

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

public sealed record MaterialSurroundings {
    public Seq<MaterialSupply> Supplies { get; init; }

    // --- [WEATHERING]

    public Option<ReliefErosion> Erosion { get; init; }

    public Option<MaterialWash> Wash { get; init; }

    // --- [MEASURES]

    public Option<ReliefMeasure.Sky> SkyView { get; init; }

    public Option<UnitsNet.Length> Finest { get; init; }

    public Option<int> HeightCycles { get; init; }

    public Option<(MaterialProperty Property, RegionRule Rule)> Grouping { get; init; }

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

public closed record MaterialDomain {
    public sealed record Tile(PixelExtent Extent) : MaterialDomain {
        public Option<UnitsNet.Length> Width { get; init; }

        public (WrapMode Across, WrapMode Down) Edges { get; init; } = (WrapMode.Periodic, WrapMode.Periodic);

        public Option<UnitsNet.Length> Overlap { get; init; }

        public Option<UnitsNet.Length> Feather { get; init; }

        public Option<float> Stretch { get; init; }
    }

    public sealed record Object(MaterialAtlas Atlas) : MaterialDomain;

    public Vector3 OriginMeters { get; init; }

    public Quaternion Turn { get; init; } = Quaternion.Identity;

    public MaterialInstance Instance { get; init; } = new();

    public MaterialSurroundings Surroundings { get; init; } = new();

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
