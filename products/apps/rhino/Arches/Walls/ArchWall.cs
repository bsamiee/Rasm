using System.Numerics;
using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;

namespace Arches.Walls;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchWallStation(double Across, double CrestElevation, double Depth);

internal sealed record ArchWall(double Top, double Depth) {
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Guid Source { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Option<double> CrestElevation { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<ArchWallStation> Stations { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Option<ArchWall>> Bays { get; init; }

    public Option<ArchWall> AtBay(int index)
        => index < 0 ? None : Bays.IsEmpty ? Some(this)
            : Bays.At(index).Bind(identity).Map(bay => bay.Source == Guid.Empty ? bay with { Source = Source } : bay);

    public static Option<ArchWall> Along(Seq<ArchWall> walls)
        => walls.Head.Map(first => walls is [_] || first.Bays.IsEmpty ? first : first with {
            Bays = first.Bays.Map((_, index) => walls.Choose(wall => wall.AtBay(index)).Head).Strict(),
        });

    public WallLoad Load(Arch bay, Complex gravity) {
        double span = bay.Length;
        double vertical = span * Complex.Abs(gravity);
        double datum = bay.Facing.Origin.Z;
        double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(Depth);
        return Stations.IsEmpty
            ? new WallLoad.Uniform(CrestElevation.Map(Height).IfNone(() => (Top - bay.Stilt) * -gravity.Imaginary / vertical), Depth / depth)
            : new WallLoad.Profile(Stations.Map(station => (station.Across / span, Height(station.CrestElevation), station.Depth / depth)).Strict());

        double Height(double elevation) => (elevation - datum) / vertical;
    }
}

internal sealed record CutArch(Guid Id, Arch State);

internal sealed record WallCuts(Guid Wall, Seq<CutArch> Arches, Seq<Point3d> Corners);

internal sealed record CutWall(WallCuts Cuts, GeometryBase Whole) {
    private static readonly DictionaryCodec<WallCuts> s_cuts = DictionaryCodec.Json<WallCuts>(nameof(WallCuts), version: 1);

    private static readonly ICache<uint, Option<CutWall>> s_walls = new ConcurrentLruBuilder<uint, Option<CutWall>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static DictionaryCodec<CutWall> Codec { get; } = new(nameof(CutWall), 1,
        static wall => s_cuts.Encode(wall.Cuts).Bind(stored =>
            Fault.Unless(stored.Set(nameof(Whole), wall.Whole), RhinoReason.Unwritable, wall.Cuts.Wall).Map(_ => stored)),
        static stored => from cuts in s_cuts.Decode(stored)
                         from whole in stored.Required<GeometryBase>(nameof(Whole))
                         select new CutWall(cuts, whole)) {
        Transformed = Some<Func<CutWall, Transform, Fin<CutWall>>>(static (wall, motion) => wall.Moved(motion)),
    };

    public static DictionaryCodec<Seq<Placed<MasonryOpening>>> Openings { get; } = DictionaryCodec.Placed<MasonryOpening>(nameof(MasonryOpening), version: 1);

    public Transform Motion { get; private init; } = Transform.Identity;

    public static Option<CutWall> Of(RhinoObject wall)
        => wall.Geometry is Brep { HasUserData: true } or Extrusion { HasUserData: true }
            ? s_walls.GetOrAdd(wall.RuntimeSerialNumber, _ => Codec.Read(wall.Geometry).ToOption().Flatten()) : None;

    public static Seq<Point3d> CornersOf(GeometryBase wall)
        => wall switch {
            Brep brep => toSeq(brep.Vertices.Select(static vertex => vertex.Location)).Strict(),
            Extrusion extrusion => WallFit.Solid(extrusion).ToOption().Map(static solid => {
                using Brep owned = solid;
                return CornersOf(owned);
            }).IfNone([]),
            _ => [],
        };

    public bool Shapes(GeometryBase wall, double tolerance) {
        Seq<Point3d> corners = CornersOf(wall);
        return corners.Count == Cuts.Corners.Count
            && corners.Zip(Cuts.Corners).ForAll(pair => pair.First.DistanceTo(Motion * pair.Second) <= tolerance);
    }

    public bool Holds(Seq<CutArch> arches)
        => Motion == Transform.Identity && Cuts.Arches.Count == arches.Count
            && arches.ForAll(arch => Cuts.Arches.Exists(known => known.Id == arch.Id && known.State.Coincides(arch.State, 0d)));

    private Fin<CutWall> Moved(Transform motion) {
        GeometryBase whole = Whole.Duplicate();
        return Fault.Unless(whole.Transform(motion), RhinoReason.Declined, motion).Map(_ => this with { Whole = whole, Motion = motion });
    }
}
