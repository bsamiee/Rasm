using System.Numerics;
using System.Text.Json.Serialization;
using Rasm.Masonry.Stability;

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
