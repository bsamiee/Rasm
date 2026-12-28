using System.ComponentModel;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialImport(string Name, MaterialMaps Maps, Seq<string> Unread) {
    [Description("Width of a repeat the relief in meters was worked out for, where the source states none. Ask for the real one and lay the maps at it")]
    public Option<UnitsNet.Length> AssumedWidth { get; init; }
}

public abstract record MaterialFormat {
    public static Seq<MaterialFormat> Listed => [new MaterialX(), new GltfMaterials(), new UsdMaterials(), new MaterialExr(), new TextureSet()];

    public abstract string Name { get; }

    public abstract Seq<string> Extensions { get; }

    public virtual Seq<string> Written => Extensions;

    public virtual Seq<material_property> Properties => material_texel.Stored.Map(static channel => channel.Property).Strict();

    public static Option<MaterialFormat> Of(string path)
        => Listed.Find(format => format.Holds(path)) || Some<MaterialFormat>(new TextureSet()).Filter(_ => Directory.Exists(path));

    public bool Holds(string path) => Extensions.Exists(extension => path.EndsWith(extension, StringComparison.OrdinalIgnoreCase));

    public abstract Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps);

    public abstract IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file);

    public abstract IO<Seq<MaterialImport>> Read(string path);

    public IO<Seq<string>> Write(MaterialMaps maps, string path)
        => from target in IO.lift(() => FilePath.From(Path.GetFullPath(path)))
           from files in Files(maps, Path.GetFileName(target.To()))
           from placed in IO.lift(() => files.Traverse(file => FilePath.From(Path.GetFullPath(file.Name, target.Folder.To())).Map(at => (Target: at, file.Source))).As())
           from saved in FilePublication.Together(placed, FileWriteMode.Overwrite, Durability.Atomic)
           select placed.Map(static file => file.Target.To()).Strict();
}
