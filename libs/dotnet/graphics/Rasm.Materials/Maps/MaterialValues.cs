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
}

public sealed record MaterialValues {
    public static MaterialValues Empty { get; } = new(material_texel.Unformed, default);

    public material_texel Texel { get; }
    internal HashSet<int> Lanes { get; }

    private MaterialValues(material_texel texel, HashSet<int> lanes)
        => (Texel, Lanes) = (lanes.Contains((int)material_property.coat_height) ? texel : texel with { coat_height = texel.height }, lanes);

    // --- [CREATION]

    public static MaterialValues Of(material_texel texel)
        => Of(texel, texel) switch {
            var stated when texel.coat_height == material_texel.Unformed.coat_height => stated.Without(material_property.coat_height),
            var stated => stated,
        };

    public static MaterialValues Of(material_texel least, material_texel most) {
        float[] low = MaterialTexels.Floats(ref least).ToArray();
        float[] high = MaterialTexels.Floats(ref most).ToArray();
        return new(least, toHashSet(Enumerable.Range(0, low.Length).Where(lane => low[lane] == high[lane])));
    }

    // --- [STATEMENTS]

    public Seq<material_property> Properties => material_texel.Stored.Map(static channel => channel.Property).Filter(Includes).Strict();

    [Description("Whether a property is known to be the same everywhere, for a derived one through every source of it")]
    public bool Includes(material_property property) => property.Sources.ForAll(source => source.Lanes.All(Lanes.Contains));

    internal Seq<(MaterialChannel Channel, int Lane, float Value)> Omitted(Seq<material_property> written)
        => material_texel.Stored.Bind(channel => toSeq(Enumerable.Range(0, channel.Lanes))
            .Filter(lane => Lanes.Contains((int)channel.Property + lane) && !written.Exists(property => property.Lanes.Contains((int)channel.Property + lane)))
            .Map(lane => (channel, lane, Texel.Values(channel.Property)[lane]))).Strict();

    // --- [CHANGES]

    public MaterialValues With(material_property property, ReadOnlySpan<float> values) => new(Texel.With(property, values), Lanes.TryAddRange(property.Lanes));

    public MaterialValues With(material_property property, int lane, float value) {
        material_texel texel = Texel;
        MaterialTexels.At(ref texel, property.Channel)[lane] = value;
        return new(texel, Lanes.TryAdd((int)property + lane));
    }

    public MaterialValues With(material_property property, LaneRange range)
        => toSeq(Enumerable.Range(0, property.Channel.Lanes)).Fold(this, (held, lane) => range.Constant(lane).Fold(held, (stated, value) => stated.With(property, lane, value)));

    internal MaterialValues Mapped(material_property property, Func<Vector4, Vector4> value) => new(Texel.With(property, value(Texel.Values(property))), Lanes);

    internal MaterialValues Without(material_property property) => new(Texel.With(property, property.Channel.Unformed.AsSpan()), Lanes.RemoveRange(property.Lanes));

    internal MaterialValues Shared(MaterialValues other) => new(Texel, Lanes.Intersect(other.Lanes).Intersect(Of(Texel, other.Texel).Lanes));
}
