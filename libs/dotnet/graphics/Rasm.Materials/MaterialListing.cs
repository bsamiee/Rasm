using System.Collections.Generic;
using System.Numerics;
using System.Numerics.Tensors;
using System.Resources;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Wacton.Unicolour;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialChannel(
    material_property Property, string Name, string Exchange, Seq<string> Inputs, bool Color, bool Derived, Seq<material_property> Sources, material_transform Transform, int Lanes,
    parameter_unit Unit, string Code, float Least, float Most, string Meaning, Seq<float> Unformed) {
    internal bool Covers(MaterialChannel other) => other.Property != Property && Property <= other.Property && (int)other.Property + other.Lanes <= (int)Property + Lanes;
}

public sealed record MaterialCase(string Name, long Value);

public sealed record MaterialParameter(
    string Path, int Offset, string Meaning, parameter_unit Unit, string Code, material_scalar Scalar, int Lanes, bool Color) {
    public Option<string> Enumeration { get; init; }
    public ImmutableArray<MaterialCase> Cases { get; init; } = [];
    public Option<double> Least { get; init; }
    public Option<double> Most { get; init; }
    public Option<double> UsualLeast { get; init; }
    public Option<double> UsualMost { get; init; }

    public bool CanVary => Cases.IsEmpty && Scalar is material_scalar.float32 or material_scalar.int32 or material_scalar.uint32;

    public Option<MaterialCase> Case(string name) => toSeq(Cases).Find(held => string.Equals(held.Name, name, StringComparison.Ordinal));

    public Option<string> Choice(double value) => toSeq(Cases).Find(held => held.Value == value).Map(static held => held.Name);

    public static Unicolour ReadColor(Arr<double> lanes)
        => new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2], toSeq(lanes).At(3).IfNone(1d));

    public Arr<double> ColorLanes(Unicolour color) => Gamut.StandardRgb.Linear(color) switch {
        var rgb when Lanes is 4 => [rgb.X, rgb.Y, rgb.Z, rgb.W],
        var rgb => [rgb.X, rgb.Y, rgb.Z],
    };

    public Fin<JsonNode> Encode(string name)
        => Case(name).Map<JsonNode>(static held => JsonValue.Create(held.Name)).ToFin(Fault.Of(ImagingReason.Missing, name));

    public Fin<JsonNode> Encode(Arr<double> lanes)
        => Fault.Unless(lanes.Count == Lanes && lanes.ForAll(lane => double.IsFinite(lane)
            && (Scalar is material_scalar.float32 || double.IsInteger(lane))
            && (Cases.IsEmpty || Cases.Any(item => item.Value == lane))
            && Least.ForAll(least => lane >= least) && Most.ForAll(most => lane <= most)), ImagingReason.Range, (Path, lanes))
            .Map(_ => lanes switch {
                [var value] => Choice(value).Match(Some: static name => JsonValue.Create(name), None: () => Encode(value)),
                _ => new JsonArray([.. lanes.Map(Encode)]),
            });

    public JsonNode Encode(double lane) => Scalar switch {
        material_scalar.float32 => JsonValue.Create((float)lane),
        material_scalar.int32 => JsonValue.Create((int)lane),
        material_scalar.uint32 or material_scalar.uint16 or material_scalar.uint8 => JsonValue.Create((uint)lane),
    };

    public double[] Read(ReadOnlySpan<byte> record) {
        double[] lanes = new double[Lanes];
        ignore(Scalar switch {
            material_scalar.float32 => Copied<float, double>(record[Offset..], lanes),
            material_scalar.uint32 => Copied<uint, double>(record[Offset..], lanes),
            material_scalar.int32 => Copied<int, double>(record[Offset..], lanes),
            material_scalar.uint16 => Copied<ushort, double>(record[Offset..], lanes),
            material_scalar.uint8 => Copied<byte, double>(record[Offset..], lanes),
        });
        return lanes;

        static Unit Copied<TLane, TValue>(ReadOnlySpan<byte> bytes, Span<TValue> values) where TLane : unmanaged, INumberBase<TLane> where TValue : unmanaged, INumberBase<TValue> {
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, TLane>(bytes)[..values.Length], values);
            return unit;
        }
    }
}

public sealed record MaterialPreset(string Name, ImmutableDictionary<string, ImmutableArray<double>> Values) {
    public Option<string> Source { get; init; }
    public ImmutableDictionary<string, string> Names { get; init; } = [];

    public Option<Arr<double>> Lanes(string path) => Values.TryGetValue(path, out ImmutableArray<double> lanes) ? Some(toArray(lanes)) : None;
}

public sealed record MaterialMember(string Path, int Offset, string Part);

public sealed record MaterialStage(
    string Name, int Size, ImmutableArray<MaterialParameter> Parameters, ImmutableArray<MaterialMember> Parts, ImmutableArray<MaterialPreset> Presets) {
    public material_role Role { get; init; }
    public int Surfaces { get; init; }
    public float Width { get; init; }

    public Option<MaterialPreset> Preset(string name) => toSeq(Presets).Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal));

    public bool IsColor(material_varying control) => Parameters.Any(parameter => parameter.Color && control.offset >= parameter.Offset &&
        control.offset < parameter.Offset + int.Min(3, parameter.Lanes) * parameter.Scalar.Size);
}

public sealed record MaterialListing {
    public string Digest { get; init; } = "";
    public JsonElement Interface { get; init; }
    public ImmutableArray<MaterialStage> Stages { get; init; } = [];
    public ImmutableArray<MaterialStage> Parts { get; init; } = [];
    public ImmutableArray<MaterialChannel> Channels { get; init; } = [];

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(), new OptionConverterFactory(), new SeqConverterFactory() },
    };

    public static ReadOnlyMemory<byte> Source { get; } = Embedded();

    public static MaterialListing Current { get; } = Read(Source.Span);

    private static readonly FrozenDictionary<string, MaterialChannel> s_channels = Current.Channels.ToFrozenDictionary(static channel => channel.Exchange, StringComparer.Ordinal);

    public static Option<MaterialChannel> Channel(string exchange) => Optional(s_channels.GetValueOrDefault(exchange));

    public static MaterialListing Read(ReadOnlySpan<byte> source) => JsonSerializer.Deserialize<MaterialListing>(source, s_json) ?? throw new JsonException(nameof(MaterialListing));

    private static byte[] Embedded() {
        using Stream listing = typeof(MaterialListing).Assembly.GetManifestResourceStream("materials.json") ?? throw new MissingManifestResourceException("materials.json");
        byte[] bytes = new byte[listing.Length];
        listing.ReadExactly(bytes);
        return bytes;
    }

    // --- [PRESETS]

    public Option<MaterialStage> Stage(string name) => (toSeq(Stages) + toSeq(Parts)).Find(stage => string.Equals(stage.Name, name, StringComparison.Ordinal));

    internal static TRecord Preset<TRecord>(string name) where TRecord : unmanaged {
        MaterialStage stage = Current.Stage(typeof(TRecord).Name).IfNone(static () => throw new MissingManifestResourceException(typeof(TRecord).Name));
        ImmutableDictionary<string, ImmutableArray<double>> values = stage.Preset(name).IfNone(() => throw new MissingManifestResourceException(name)).Values;
        byte[] record = new byte[stage.Size];
        _ = toSeq(stage.Parameters).Fold(unit, (_, parameter) => values.GetValueOrDefault(parameter.Path, []).AsSpan() switch {
            [] => unit,
            var lanes => parameter.Scalar switch {
                material_scalar.float32 => Stored<float>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.uint32 => Stored<uint>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.int32 => Stored<int>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.uint16 => Stored<ushort>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.uint8 => Stored<byte>(lanes, record.AsSpan(parameter.Offset)),
            },
        });
        return MemoryMarshal.Read<TRecord>(record);
    }

    private static Unit Stored<TLane>(ReadOnlySpan<double> lanes, Span<byte> at) where TLane : unmanaged, INumberBase<TLane> {
        TensorPrimitives.ConvertTruncating(lanes, MemoryMarshal.Cast<byte, TLane>(at));
        return unit;
    }
}
