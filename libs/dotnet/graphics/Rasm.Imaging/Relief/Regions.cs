using System.ComponentModel;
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

[Description("What makes one region: texels that touch and whose value lies in a range, as the stones of a wall that stand out of its joints")]
public sealed record RegionRule(LevelRange Levels) {
    [Description("Channel the value stands in")][Range(0, 3)] public int Channel { get; init; }
    [Description("Greatest difference between neighbors in one region")] public float Step { get; init; } = float.PositiveInfinity;
    [Description("Joins texels that touch at a corner alone")] public bool Diagonal { get; init; }
    [Description("Most regions. Later ones, as rows are read, are left out. Omit for all of them")] public Option<int> Capacity { get; init; }
}

[Description("Raw block that stones, boards or tiles are cut from, and how each was laid, as standard deviations among them")]
public sealed record RegionStock {
    [Description("Of the place in the block each was cut from")] public Vector3 SpreadMeters { get; init; }
    [Description("Of the turn it was cut with")] public Angle Turn { get; init; }
    [Description("Of the slope it was laid with")][Range(0f, 1f)] public float Tilt { get; init; }
    [Description("Of how far it stands proud")] public UnitsNet.Length Rise { get; init; }
    [Description("Another one cuts and lays all of them elsewhere")] public uint Seed { get; init; }

    public imaging_region_stock Parameters() => new() { spread = SpreadMeters, turn = (float)Turn.Radians, tilt = Tilt, rise = (float)Rise.Meters, seed = Seed };
}

public sealed record RegionSearch(ReliefGrid Grid, RegionRule Rule) {
    [Description("Texture of whole numbers whose borders no region crosses, as the stones a mason drew")] public Option<Picture> Elements { get; init; }
    [Description("Mesh the picture lies on. A region is then measured there, and goes on where the surface does, so one that chart borders cut is one region")] public Option<ReliefMesh> Mesh { get; init; }
    [Description("Where in the raw block each region is cut from, and how it is laid, as GivenOutline.Stock states them for a material")] public RegionStock Stock { get; init; } = new();
}

[SmartEnum<string>]
public sealed partial class RegionTrait {
    [Description("Square meters")] public static readonly RegionTrait Area = new("area", static region => region.area);
    [Description("Meters along the axis")] public static readonly RegionTrait Length = new("length", static region => 2f * region.half_extent.X);
    [Description("Meters across the axis")] public static readonly RegionTrait Width = new("width", static region => 2f * region.half_extent.Y);
    [Description("Length over width")] public static readonly RegionTrait Proportion = new("proportion", static region => region.half_extent == Vector2.Zero ? 1f : region.half_extent.X / region.half_extent.Y);

    [UseDelegateFromConstructor]
    public partial float Of(imaging_region region);
}

[Description("Regions found in a picture. Each has its area, its middle and its axis in meters, and a key that names it from run to run. The pictures say which of them a texel lies in, and are drawn once something reads them")]
public sealed record RegionMap(
    PixelExtent Extent, RegionSearch Search,
    [property: Description("A region at each entry the pictures name. Entry 0 stands for no region, and one that joined another holds an area of 0")] ReadOnlyMemory<imaging_region> Entries) {
    [Description("Entry each texel lies in, for a brush that stays inside a region, or a field or a table that reads it")] public required Picture Indices { get; init; }
    [Description("The same as whole numbers, which a material takes as its regions")] public required Picture Names { get; init; }
    [Description("Meters from the middle of its region along the axis and across it, then both over the half length and half width")] public required Picture Places { get; init; }
    [Description("Place in the raw block each texel was cut from, in meters")] public required Picture Cuts { get; init; }
    [Description("Meters its region stands proud, then its slope to the right and down")] public required Picture Lifts { get; init; }

    public Seq<imaging_region> Regions => toSeq(Entries.ToArray()).Filter(static region => region.area > 0f).Strict();

    // --- [FOLLOWING]

    [Description("Four numbers of each region over all its texels, as a tint, and others outside every region")]
    public Picture Drawn(Func<imaging_region, Vector4> value, Vector4 outside = default) {
        int width = int.Clamp(Entries.Length, 1, 1 << 12);
        Vector4[] rows = [.. Enumerable.Range(0, (int.Max(Entries.Length, 1) + width - 1) / width * width).Select(entry =>
            entry is 0 ? outside : entry < Entries.Length && Entries.Span[entry] is { area: > 0f } region ? value(region) : default)];
        return new Picture.Positional(Indices, new PositionalOperation.Matte(Picture.Table(rows, width).ThrowIfFail()));
    }

    [Description("A number of each region as a field, which an effect, a pattern or a mask follows")]
    public Field Number(Func<imaging_region, float> value, float outside = 0f)
        => Field.Of(Some(Drawn(region => new Vector4(value(region)), new Vector4(outside))), Sampling.Nearest);

    [Description("The regions chosen, as a mask")]
    public Mask Within(Func<imaging_region, bool> chosen)
        => new(MaskOperation.Multiply, MaskKey.Value, Some(Drawn(region => chosen(region) ? Vector4.One : Vector4.Zero)), Inverted: false);

    [Description("Middle and axis of a region, as an effect or a pattern is placed. None on a mesh, whose regions stand in the space of the object")]
    public Option<FieldPlacement> Placement(imaging_region region) {
        ReliefGrid grid = Search.Grid;
        return Search.Mesh.IsSome ? None : new FieldPlacement(
            UnitPoint.Clamped(new Vector2(
                Wrapped(grid.Across, region.centroid.X / ((float)grid.Width.Meters * Extent.Width)), Wrapped(grid.Down, region.centroid.Y / ((float)grid.Height.Meters * Extent.Height)))),
            Angle.FromRadians(double.Atan2(-region.axis.Y, region.axis.X)));

        static float Wrapped(WrapMode edge, float share) => edge == WrapMode.Periodic ? share - float.Floor(share) : share;
    }

    [Description("The regions once a warp has moved the picture they were found in")]
    internal RegionMap Moved(Warp warp)
        => this with {
            Indices = Indices.Through(warp, PlaneRole.ObjectId),
            Places = Places.Through(warp, PlaneRole.Position),
            Cuts = Cuts.Through(warp, PlaneRole.Position),
            Lifts = Lifts.Through(warp, PlaneRole.Position),
        };
}
