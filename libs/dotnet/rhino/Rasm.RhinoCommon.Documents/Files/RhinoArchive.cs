using Rasm.RhinoCommon.Documents.Host;
using Rhino.FileIO;
using Rhino.Runtime;
using System.Diagnostics.CodeAnalysis;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record HostArchive(
    [property: JsonPropertyName("archive3dm")] int Version, [property: JsonPropertyName("opennurbs")] int OpenNurbs, [property: JsonPropertyName("data")] byte[] Data);

[JsonSourceGenerationOptions(RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(HostArchive))]
internal sealed partial class HostArchives : JsonSerializerContext;

public sealed class RhinoArchive : IEquatable<RhinoArchive> {
    private readonly byte[] _data;

    public int Version { get; }

    public uint OpenNurbs { get; }

    private RhinoArchive(int version, uint openNurbs, byte[] data) => (Version, OpenNurbs, _data) = (version, openNurbs, data);

    public ReadOnlyMemory<byte> Data => _data;

    public static Fin<RhinoArchive> From(int version, uint openNurbs, ReadOnlySpan<byte> data) => Admitted(version, openNurbs, data.ToArray());

    public static Fin<RhinoArchive> FromJson(string json)
        => Try.lift(() => JsonSerializer.Deserialize(json, HostArchives.Default.HostArchive)).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(RhinoArchive), inner: error))
            .Bind(static archive => Conversions.Required(archive, subject: typeof(RhinoArchive)))
            .Bind(static held => Admitted(held.Version, unchecked((uint)held.OpenNurbs), held.Data));

    public static Fin<RhinoArchive> FromObject(CommonObject value, Option<SerializationOptions> options = default) => Serialized(value, options).Bind(FromJson);

    public string ToJson() => JsonSerializer.Serialize(new HostArchive(Version, unchecked((int)OpenNurbs), _data), HostArchives.Default.HostArchive);

    public Fin<T> ToObject<T>() where T : CommonObject => Read<T>(() => CommonObject.FromBase64String(Version, unchecked((int)OpenNurbs), Convert.ToBase64String(_data)));

    public bool Equals([NotNullWhen(true)] RhinoArchive? other)
        => other is not null && Version == other.Version && OpenNurbs == other.OpenNurbs && _data.AsSpan().SequenceEqual(other._data);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is RhinoArchive other && Equals(other);

    public override int GetHashCode() {
        HashCode hash = new();
        hash.Add(Version);
        hash.Add(OpenNurbs);
        hash.AddBytes(_data);
        return hash.ToHashCode();
    }

    public static Fin<string> Serialized(CommonObject value, Option<SerializationOptions> options)
        => Try.lift(() => value.ToJSON(options.IfNone(static () => new SerializationOptions()))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, value.GetType(), inner: error))
            .Bind(json => Conversions.Present(json).ToFin(Fault.Of(RhinoReason.Unwritable, value.GetType())));

    public static Fin<T> Deserialized<T>(string json) where T : CommonObject => Read<T>(() => CommonObject.FromJSON(json));

    private static Fin<T> Read<T>(Func<CommonObject?> read) where T : CommonObject
        => Try.lift(read).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => Calls.Checked<T>(value, typeof(T)));

    private static Fin<RhinoArchive> Admitted(int version, uint openNurbs, byte[] data)
        => from released in Fault.Unless(version > 0, RhinoReason.OutOfRange, version)
           from present in Fault.Unless(data.Length > 0, RhinoReason.Invalid, typeof(RhinoArchive))
           select new RhinoArchive(version, openNurbs, data);
}
