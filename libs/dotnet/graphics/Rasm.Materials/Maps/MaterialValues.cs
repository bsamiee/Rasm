using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Materials.Interchange;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialValues(material_texel Texel, Seq<material_property> Properties) {
    public static MaterialValues Empty { get; } = new(material_texel.Unformed, []);
    internal HashSet<int> Components { get; private init; }

    internal static MaterialValues Of(material_texel texel, HashSet<material_property> varying = default)
        => new(texel, material_texel.Stored.Map(static channel => channel.Property).Filter(property =>
            !varying.Contains(property) && (property is not material_property.coat_height || texel.coat_height != material_texel.Unformed.coat_height)).Strict());

    public bool Includes(material_property property) => Properties.Exists(held => held == property);

    internal Seq<(TextureLane Lane, float Value)> Omitted(Seq<material_property> planes) {
        Seq<material_property> stored = Properties + planes;
        return material_texel.Stored.Bind(channel => toSeq(Enumerable.Range(0, channel.Lanes))
            .Filter(index => Components.Contains((int)channel.Property + index) && !stored.Exists(property =>
                (int)property <= (int)channel.Property + index && (int)property + property.Channel.Lanes > (int)channel.Property + index))
            .Map(index => (new TextureLane(channel, index), Texel.Values(channel.Property)[index])));
    }

    public MaterialValues Measured(material_property property, int width, Func<ReadOnlySpan2D<float>> samples, bool components = false) {
        MaterialChannel channel = property.Channel;
        ReadOnlySpan2D<float> rows = samples();
        int stride = rows.Width / width;
        ReadOnlySpan<int> first = MemoryMarshal.Cast<float, int>(rows.GetRowSpan(0));
        bool constant = !channel.Derived && ((first[stride..].SequenceEqual(first[..^stride])
            && Enumerable.Range(1, rows.Height - 1).All(index => Bytes(index).SequenceEqual(Bytes(0))))
            || (stride > channel.Lanes && Enumerable.Range(0, channel.Lanes).All(Constant)));
        MaterialValues previous = this with {
            Properties = Properties.Filter(held => held != property).Strict(),
            Components = Components.Filter(index => index < (int)property || index >= (int)property + channel.Lanes),
        };
        return constant switch {
            true => previous with { Texel = Texel.With(property, rows.GetRowSpan(0)[..channel.Lanes]), Properties = previous.Properties.Add(property) },
            false when components && !channel.Derived && channel.Lanes > 1 => Enumerable.Range(0, channel.Lanes).Where(Constant)
                .Aggregate(previous, (held, lane) => held.With(channel, lane, samples().GetRowSpan(0)[lane])),
            false => previous,
        };

        ReadOnlySpan<int> Bytes(int index) => MemoryMarshal.Cast<float, int>(samples().GetRowSpan(index));

        bool Constant(int lane) {
            int initial = Bytes(0)[lane];
            using MemoryOwner<int> row = MemoryOwner<int>.Allocate(width);
            return Enumerable.Range(0, samples().Height).All(index => {
                Bytes(index).AsSpan2D(width, stride).GetColumn(lane).CopyTo(row.Span);
                return !row.Span.ContainsAnyExcept(initial);
            });
        }
    }

    internal MaterialValues With(MaterialChannel channel, int lane, float value) {
        material_texel texel = Texel;
        MaterialTexels.At(ref texel, channel)[lane] = value;
        return this with { Texel = texel, Components = Components.TryAdd((int)channel.Property + lane) };
    }
}
