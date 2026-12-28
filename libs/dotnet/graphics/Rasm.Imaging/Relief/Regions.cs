using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Relief;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RegionRule(LevelRange Levels) {
    [Range(0, 3)] public int Channel { get; init; }
    public float Step { get; init; } = float.PositiveInfinity;
    public bool Diagonal { get; init; }
    public Option<int> Capacity { get; init; }
}

public sealed record RegionStock {
    public Vector3 SpreadMeters { get; init; }
    public Angle Turn { get; init; }
    [Range(0f, 1f)] public float Tilt { get; init; }
    public UnitsNet.Length Rise { get; init; }
    public uint Seed { get; init; }

    public imaging_region_stock Parameters() => new() { spread = SpreadMeters, turn = (float)Turn.Radians, tilt = Tilt, rise = (float)Rise.Meters, seed = Seed };
}

public sealed record RegionSearch(ReliefGrid Grid, RegionRule Rule) {
    public Option<Picture> Elements { get; init; }
    public Option<ReliefMesh> Mesh { get; init; }
    public RegionStock Stock { get; init; } = new();
}

[SmartEnum<string>]
public sealed partial class RegionTrait {
    public static readonly RegionTrait Area = new("area", static region => region.area);
    public static readonly RegionTrait Length = new("length", static region => 2f * region.half_extent.X);
    public static readonly RegionTrait Width = new("width", static region => 2f * region.half_extent.Y);
    public static readonly RegionTrait Proportion = new("proportion", static region => region.half_extent == Vector2.Zero ? 1f : region.half_extent.X / region.half_extent.Y);

    [UseDelegateFromConstructor]
    public partial float Of(imaging_region region);
}

public sealed record RegionMap(
    PixelExtent Extent, RegionSearch Search,
    ReadOnlyMemory<imaging_region> Entries) {
    public required Picture Indices { get; init; }
    public required Picture Names { get; init; }
    public required Picture Places { get; init; }
    public required Picture Cuts { get; init; }
    public required Picture Lifts { get; init; }

    public Seq<imaging_region> Regions => toSeq(Entries.ToArray()).Filter(static region => region.area > 0f).Strict();

    // --- [FOLLOWING]

    public Picture Drawn(Func<imaging_region, Vector4> value, Vector4 outside = default) {
        int width = int.Clamp(Entries.Length, 1, 1 << 12);
        Vector4[] rows = [.. Enumerable.Range(0, (int.Max(Entries.Length, 1) + width - 1) / width * width).Select(entry =>
            entry is 0 ? outside : entry < Entries.Length && Entries.Span[entry] is { area: > 0f } region ? value(region) : default)];
        return new Picture.Positional(Indices, new PositionalOperation.Matte(Picture.Table(rows, width).ThrowIfFail()));
    }

    public Field Number(Func<imaging_region, float> value, float outside = 0f)
        => Field.Of(Some(Drawn(region => new Vector4(value(region)), new Vector4(outside))), Sampling.Nearest);

    public Mask Within(Func<imaging_region, bool> chosen)
        => new(MaskOperation.Multiply, MaskKey.Value, Some(Drawn(region => chosen(region) ? Vector4.One : Vector4.Zero)), Inverted: false);

    public Option<FieldPlacement> Placement(imaging_region region) {
        ReliefGrid grid = Search.Grid;
        return Search.Mesh.IsSome ? None : new FieldPlacement(
            UnitPoint.Clamped(new Vector2(
                Wrapped(grid.Across, region.centroid.X / ((float)grid.Width.Meters * Extent.Width)), Wrapped(grid.Down, region.centroid.Y / ((float)grid.Height.Meters * Extent.Height)))),
            Angle.FromRadians(double.Atan2(-region.axis.Y, region.axis.X)));

        static float Wrapped(WrapMode edge, float share) => edge is WrapMode.Periodic ? share - float.Floor(share) : share;
    }

    internal RegionMap Moved(Warp warp)
        => this with {
            Indices = Indices.Through(warp, PlaneRole.ObjectId),
            Places = Places.Through(warp, PlaneRole.Position),
            Cuts = Cuts.Through(warp, PlaneRole.Position),
            Lifts = Lifts.Through(warp, PlaneRole.Position),
        };
}
