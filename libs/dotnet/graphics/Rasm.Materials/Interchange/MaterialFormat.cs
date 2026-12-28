using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialImport(string Name, MaterialMaps Maps, [property: Description("Nodes, files and parts of the source that were not read, by the names it gives them")] Seq<string> Unread) {
    [Description("Width of a repeat the relief in meters was worked out for, where the source states none. Ask for the real one and lay the maps at it")]
    public Option<UnitsNet.Length> AssumedWidth { get; init; }

    [Description("Every material of a file of any format, of a picture, or of a folder or archive of pictures")]
    public static IO<Seq<MaterialImport>> Open(string path)
        => IO.lift(() => MaterialFormat.Of(path).ToFin(Fault.Of(ImagingReason.UnknownFormat, path))).Bind(format => format.Read(path));
}

public abstract record MaterialFormat {
    public static Seq<MaterialFormat> Listed => [new MaterialX(), new GltfMaterials(), new UsdMaterials(), new MaterialExr(), new TextureSet()];

    public abstract string Name { get; }

    public abstract Seq<string> Extensions { get; }

    [Description("Extensions it also writes")]
    public virtual Seq<string> Written => Extensions;

    [Description("Properties a file of it can show, for a caller that forms its maps for this format")]
    public virtual Seq<MaterialProperty> Properties => material_texel.Properties;

    public static Option<MaterialFormat> Of(string path)
        => Listed.Find(format => format.Holds(path)) || Some<MaterialFormat>(new TextureSet()).Filter(_ => Directory.Exists(path) || PictureFile.Extensions.Contains(Path.GetExtension(path)));

    public bool Holds(string path) => Extensions.Exists(extension => path.EndsWith(extension, StringComparison.OrdinalIgnoreCase));

    [Description("What a receiver of these maps is left with, one row for each property the material uses")]
    public abstract Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps);

    public abstract IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file);

    public abstract IO<Seq<MaterialImport>> Read(string path);

    [Description("Writes the file with the pictures it needs beside it, all of them or none, and gives their paths")]
    public IO<Seq<string>> Write(MaterialMaps maps, string path)
        => from target in IO.lift(() => FilePath.From(Path.GetFullPath(path)))
           from files in Files(maps, Path.GetFileName(target.To()))
           from placed in IO.lift(() => files.Traverse(file => FilePath.From(Path.GetFullPath(file.Name, target.Folder.To())).Map(at => (Target: at, file.Source))).As())
           from saved in FilePublication.Together(placed, FileWriteMode.Overwrite, Durability.Atomic)
           select placed.Map(static file => file.Target.To()).Strict();
}

[Description("What a glTF or USD file shows its material on. Without one it is a sheet of one repeat, or nothing for maps of an object")]
public sealed class MaterialShape {
    private readonly Func<MaterialMaps, Fin<Option<MeshBody>>> _body;

    private MaterialShape(Func<MaterialMaps, Fin<Option<MeshBody>>> body) => _body = body;

    public static MaterialShape Alone { get; } = new(static _ => Option<MeshBody>.None);

    [Description("Flat, at its real size, with as many repeats across and down")]
    public static MaterialShape Sheet(int across = 1, int down = 1)
        => new(maps => Fault.Unless(across > 0 && down > 0, ImagingReason.Range, (across, down)).Map(_ => Some(Flat(maps, new Vector2(across, down)))));

    [Description("The object the maps are for, at its place")]
    public static MaterialShape Mesh(MeshBody body)
        => new(_ => from whole in Fault.Unless(!body.Triangles.IsEmpty && !body.Normals.Values.IsEmpty && !body.Coordinates.Values.IsEmpty,
                        ImagingReason.Missing, (body.Triangles.Length, body.Normals.Values.Length, body.Coordinates.Values.Length))
                    from split in body.ByVertex()
                    select Some(split.Framed()));

    internal static Fin<Option<MeshBody>> Geometry(Option<MaterialShape> stated, MaterialMaps maps)
        => stated.IfNone(() => maps.Placement is MapPlacement.Unwrapped ? Alone : Sheet())._body(maps);

    private static MeshBody Flat(MaterialMaps maps, Vector2 repeats) {
        Vector2 half = maps.Pitch.Map(pitch => (float)pitch.Meters * new Vector2(maps.Extent.Width, maps.Extent.Height)).IfNone(Vector2.One) * repeats / 2f;
        uint[] triangles = [0u, 1u, 2u, 0u, 2u, 3u];
        return new MeshBody(new Vector3[] { new(-half.X, -half.Y, 0f), new(half.X, -half.Y, 0f), new(half.X, half.Y, 0f), new(-half.X, half.Y, 0f) }, triangles) {
            Normals = new(new[] { Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ }, triangles),
            Coordinates = new(new Vector2[] { Vector2.Zero, new(repeats.X, 0f), repeats, new(0f, repeats.Y) }, triangles),
        };
    }
}

// --- [LISTING]

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
internal sealed record FormatListing(
    ImmutableDictionary<string, FormatListing.Delivery> Deliveries, ImmutableDictionary<string, FormatListing.Gate> Weights, ImmutableDictionary<string, ImmutableDictionary<string, string>> Models,
    ImmutableDictionary<string, Seq<TextureFile>> Profiles, ImmutableDictionary<string, FormatListing.Kind> FileNames, ImmutableDictionary<string, TextureLane> PackedLetters) {
    internal sealed record Delivery(string Title, PropertyFidelity Otherwise, ImmutableDictionary<string, Seq<PropertyFidelity>> Properties);

    internal sealed record Gate {
        public Seq<string> Always { get; init; }
        public Seq<string> Changed { get; init; }
    }

    internal sealed record Kind(Seq<string> Names, Seq<TextureLane> Channels) {
        public Seq<string> FinalLetters { get; init; }
        public bool Color { get; init; }
        public Seq<TextureLane> Assumed { get; init; }
    }

    private static readonly FrozenDictionary<string, MaterialProperty> s_properties = MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Name, static channel => channel.Property, StringComparer.Ordinal);

    internal static JsonSerializerOptions Json { get; } = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower, IgnoreReadOnlyProperties = true,
        TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver()),
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower) },
    };

    internal static FormatListing Current { get; } = JsonSerializer.Deserialize<FormatListing>(MaterialListing.Source.Span, Json) ?? throw new JsonException(nameof(FormatListing));

    internal static (MaterialProperty Property, int Index) Lane(string name)
        => name.Split('.') is [var property, var lane] ? (s_properties[property], int.Parse(lane, CultureInfo.InvariantCulture)) : (s_properties[name], 0);
}
