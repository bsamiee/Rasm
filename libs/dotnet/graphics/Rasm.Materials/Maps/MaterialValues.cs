using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MapPlacement((WrapMode Across, WrapMode Down) Edges) {
    public sealed record Tile(Option<UnitsNet.Length> Width = default) : MapPlacement((WrapMode.Periodic, WrapMode.Periodic));

    public sealed record Unwrapped(Option<string> UvMap = default, Option<UnitsNet.Length> Pitch = default) : MapPlacement((WrapMode.Clamp, WrapMode.Clamp));

    public sealed record Constant : MapPlacement {
        internal Constant() : base((WrapMode.Clamp, WrapMode.Clamp)) { }
    }

    [Description("Width of a texel of a raster laid like this, where it is known")]
    public Option<UnitsNet.Length> Pitched(PixelExtent extent) => this switch {
        Tile tile => tile.Width.Map(width => width / extent.Width),
        Unwrapped map => map.Pitch,
        Constant => None,
    };
}

public sealed record MaterialValues {
    public static MaterialValues Empty { get; } = new(material_texel.Unformed, default, default);

    public material_texel Texel { get; }
    internal HashSet<int> Lanes { get; }
    internal HashSet<int> Varying { get; }

    private MaterialValues(material_texel texel, HashSet<int> lanes, HashSet<int> varying)
        => (Texel, Lanes, Varying) = (lanes.Contains((int)MaterialProperty.CoatHeight) ? texel : texel with { coat_height = texel.height }, lanes, varying);

    // --- [CREATION]

    public static MaterialValues Of(material_texel texel)
        => Of(texel, texel) switch {
            var stated when texel.coat_height == material_texel.Unformed.coat_height => stated.Without(MaterialProperty.CoatHeight),
            var stated => stated,
        };

    public static MaterialValues Of(material_texel least, material_texel most) {
        float[] low = MaterialTexels.Floats(ref least).ToArray();
        float[] high = MaterialTexels.Floats(ref most).ToArray();
        ILookup<bool, int> lanes = Enumerable.Range(0, low.Length).ToLookup(lane => low[lane] == high[lane]);
        return new(least, toHashSet(lanes[true]), toHashSet(lanes[false]));
    }

    // --- [STATEMENTS]

    public Seq<MaterialProperty> Properties => material_texel.Properties.Filter(Includes).Strict();

    [Description("Whether a property is known to be the same everywhere, for a derived one through every source of it")]
    public bool Includes(MaterialProperty property) => property.Sources.ForAll(source => source.Floats.All(Lanes.Contains));

    internal Seq<(MaterialChannel Channel, int Lane, float Value)> Omitted(Seq<MaterialProperty> written)
        => material_texel.Stored.Bind(channel => toSeq(Enumerable.Range(0, channel.Lanes))
            .Filter(lane => Lanes.Contains((int)channel.Property + lane) && !written.Exists(property => property.Floats.Contains((int)channel.Property + lane)))
            .Map(lane => (channel, lane, Texel.Values(channel.Property)[lane]))).Strict();

    // --- [CHANGES]

    public MaterialValues With(MaterialProperty property, ReadOnlySpan<float> values) => new(Texel.With(property, values), Lanes.TryAddRange(property.Floats), Varying.RemoveRange(property.Floats));

    public MaterialValues With(MaterialProperty property, int lane, float value) {
        material_texel texel = Texel;
        MaterialTexels.At(ref texel, property.Channel)[lane] = value;
        return new(texel, Lanes.TryAdd((int)property + lane), Varying.Remove((int)property + lane));
    }

    public MaterialValues With(MaterialProperty property, LaneRange range)
        => toSeq(Enumerable.Range(0, property.Channel.Lanes)).Fold(this, (held, lane) => range.Constant(lane).Match(
            Some: value => held.With(property, lane, value),
            None: () => new MaterialValues(held.Texel, held.Lanes.Remove((int)property + lane), held.Varying.TryAdd((int)property + lane))));

    internal MaterialValues Mapped(MaterialProperty property, Func<Vector4, Vector4> value) => new(Texel.With(property, value(Texel.Values(property))), Lanes, Varying);

    internal MaterialValues Without(MaterialProperty property) => new(Texel.With(property, property.Channel.Unformed.AsSpan()), Lanes.RemoveRange(property.Floats), Varying.RemoveRange(property.Floats));

    internal MaterialValues Shared(MaterialValues other) {
        MaterialValues both = Of(Texel, other.Texel);
        return new(Texel, Lanes.Intersect(other.Lanes).Intersect(both.Lanes), Varying.TryAddRange(other.Varying).TryAddRange(both.Varying));
    }
}
