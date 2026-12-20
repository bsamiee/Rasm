using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ExternalReference(Option<string> RecordedPath, Option<string> RelativePath, Option<FilePath> ResolvedPath) {
    public bool Found => ResolvedPath.IsSome;

    public sealed record LinkedBlock(
        Guid Definition,
        string Name,
        InstanceDefinitionUpdateType UpdateType,
        Option<string> RecordedPath,
        Option<string> RelativePath,
        Option<FilePath> ResolvedPath) : ExternalReference(RecordedPath, RelativePath, ResolvedPath);

    public sealed record WorksessionModel(
        uint SerialNumber,
        string Alias,
        bool Active,
        bool Attached,
        bool UpdateAvailable,
        Option<string> RecordedPath,
        Option<FilePath> ResolvedPath) : ExternalReference(RecordedPath, None, ResolvedPath);

    public sealed record EmbeddedFile(Option<Guid> Id, Option<string> RecordedPath, Option<FilePath> ResolvedPath) : ExternalReference(RecordedPath, None, ResolvedPath);

    public sealed record MaterialTexture(
        Guid Owner,
        TextureType Slot,
        Option<string> RecordedPath,
        Option<string> RelativePath,
        Option<FilePath> ResolvedPath) : ExternalReference(RecordedPath, RelativePath, ResolvedPath);

    public sealed record BitmapEntry(Guid Id, Option<string> RecordedPath, Option<FilePath> ResolvedPath) : ExternalReference(RecordedPath, None, ResolvedPath);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class References {

    // --- [RESOLUTION]

    public static Seq<FilePath> Candidates(Option<string> fullPath, Option<string> relativePath, Option<FilePath> host = default)
        => Seq(ResolvePath(host, relativePath), ResolvePath(host, fullPath))
            .Somes()
            .Choose(static path => FilePath.From(path).ToOption())
            .Distinct()
            .Strict();

    public static Option<FilePath> Resolve(FileReference reference, Option<FilePath> host = default, Option<Func<string, string?>> find = default)
        => Resolve(Conversions.Present(reference.FullPath), Conversions.Present(reference.RelativePath), host, find);

    public static Option<FilePath> Resolve(
        Option<string> fullPath, Option<string> relativePath = default, Option<FilePath> host = default, Option<Func<string, string?>> find = default)
        => Candidates(fullPath, relativePath, host).Find(static path => File.Exists(path.To()))
            || find.Bind(search => (fullPath || relativePath)
                .Bind(static raw => Conversions.Present(Path.GetFileName(raw.Replace('\\', Path.DirectorySeparatorChar))))
                .Bind(name => Conversions.Present(search(name)))
                .Bind(static found => FilePath.From(found).ToOption())
                .Filter(static path => File.Exists(path.To())));

    // --- [READS]

    public static IO<Seq<ExternalReference>> Read(RhinoDoc doc, bool checkWorksessionUpdates = false)
        => IO.lift(() => {
            Option<FilePath> host = Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());
            Option<Func<string, string?>> find = Some<Func<string, string?>>(doc.FindFile);
            Seq<ExternalReference> blocks = Conversions.Rows(doc.InstanceDefinitions)
                .Filter(static row => row is { IsDeleted: false, IsLinkedType: true, IsReference: false })
                .Map<ExternalReference>(row => LinkedBlock(row, host, find));
            Seq<ExternalReference> models = Conversions.Rows(doc.Worksession.GetModels(checkWorksessionUpdates))
                .Map<ExternalReference>(model => WorksessionEntry(model, host, find));
            Seq<ExternalReference> embedded = Conversions.Rows(doc.GetEmbeddedFilesList(missingOnly: false))
                .Choose(path => Embedded(None, path, host, find));
            Seq<ExternalReference> materialTextures = Conversions.Rows(doc.Materials)
                .Filter(static row => !row.IsDeleted)
                .Bind(material => MaterialTextures(material, host, find));
            Seq<ExternalReference> renderTextures = Conversions.Rows(doc.RenderTextures)
                .Bind(texture => Conversions.Rows(texture.FilesToEmbed).Choose(path => RenderTextureEntry(texture.Id, path, host, find)));
            Seq<ExternalReference> bitmaps = Conversions.Rows(doc.Bitmaps)
                .Filter(static entry => !entry.IsDeleted)
                .Choose(entry => Bitmap(entry, host, find));
            return (blocks + models + embedded + materialTextures + renderTextures + bitmaps).Strict();
        }).OnMainThread;

    public static IO<Seq<ExternalReference>> Read(File3dm model, Option<FilePath> host = default, Option<Func<string, string?>> find = default)
        => IO.lift(() => {
            Seq<ExternalReference> blocks = Conversions.Rows(model.AllInstanceDefinitions)
                .Filter(static row => row is { IsDeleted: false, IsLinkedType: true, IsReference: false })
                .Map<ExternalReference>(row => LinkedBlock(row, host, find));
            Seq<ExternalReference> embedded = Conversions.Rows(model.EmbeddedFiles)
                .Choose(file => Embedded(Conversions.Present(file.Id), file.Filename, host, find));
            Seq<ExternalReference> materialTextures = Conversions.Rows(model.AllMaterials)
                .Filter(static row => !row.IsDeleted)
                .Bind(material => MaterialTextures(material, host, find));
            Seq<ExternalReference> renderTextures = Conversions.Rows(model.RenderTextures)
                .Choose(texture => RenderTextureEntry(texture.Id, texture.Filename, host, find));
            Seq<ExternalReference> bitmaps = Conversions.Rows(model.AllBitmaps)
                .Filter(static entry => !entry.IsDeleted)
                .Choose(entry => Bitmap(entry, host, find));
            return (blocks + embedded + materialTextures + renderTextures + bitmaps).Strict();
        });

    // --- [HELPERS]

    private static Option<string> ResolvePath(Option<FilePath> host, Option<string> raw)
        => raw.Bind(value => {
            string normalized = value.Replace('\\', Path.DirectorySeparatorChar);
            return Path.IsPathFullyQualified(normalized)
                ? Some(normalized)
                : host.Bind(file => Try.lift(() => Path.GetFullPath(normalized, file.Folder)).ToOption());
        });

    private static ExternalReference.LinkedBlock LinkedBlock(InstanceDefinitionGeometry definition, Option<FilePath> host, Option<Func<string, string?>> find) {
        (Option<string> full, Option<string> relative) = LinkedPath(definition);
        return new ExternalReference.LinkedBlock(definition.Id, definition.Name, definition.UpdateType, full, relative, Resolve(full, relative, host, find));
    }

    internal static (Option<string> Full, Option<string> Relative) LinkedPath(InstanceDefinitionGeometry definition)
        => (Conversions.Present(definition.SourceArchive), Conversions.Present(definition.SourceArchiveRelativePath));

    private static ExternalReference.WorksessionModel WorksessionEntry(WorksessionModel model, Option<FilePath> host, Option<Func<string, string?>> find) {
        Option<string> full = Conversions.Present(model.Path);
        return new ExternalReference.WorksessionModel(
            model.SerialNumber, model.Alias, model.IsActiveModel, model.IsAttached, model.UpdateAvailable, full, Resolve(full, None, host, find));
    }

    private static Option<ExternalReference> Embedded(Option<Guid> id, string? path, Option<FilePath> host, Option<Func<string, string?>> find)
        => Conversions.Present(path)
            .Map<ExternalReference>(held => new ExternalReference.EmbeddedFile(id, Some(held), Resolve(Some(held), None, host, find)));

    private static Seq<ExternalReference> MaterialTextures(Material material, Option<FilePath> host, Option<Func<string, string?>> find)
        => MaterialPaths(material).Map(ExternalReference (held) =>
            new ExternalReference.MaterialTexture(material.Id, held.Slot, held.Full, held.Relative, Resolve(held.Full, held.Relative, host, find))).Strict();

    internal static Seq<(TextureType Slot, Option<string> Full, Option<string> Relative)> MaterialPaths(Material material) {
        Texture[] textures = material.GetTextures();
        try {
            return Conversions.Rows(textures).Map(static texture => {
                using FileReference reference = texture.FileReference;
                return (Slot: texture.TextureType, Full: Conversions.Present(reference.FullPath) || Conversions.Present(texture.FileName),
                    Relative: Conversions.Present(reference.RelativePath));
            }).Filter(static path => (path.Full || path.Relative).IsSome).Strict();
        } finally {
            System.Array.ForEach(textures, static texture => texture?.Dispose());
        }
    }

    private static Option<ExternalReference> RenderTextureEntry(Guid owner, string? path, Option<FilePath> host, Option<Func<string, string?>> find)
        => Conversions.Present(path)
            .Map<ExternalReference>(held => new ExternalReference.MaterialTexture(owner, TextureType.None, Some(held), None, Resolve(Some(held), None, host, find)));

    private static Option<ExternalReference> Bitmap(BitmapEntry entry, Option<FilePath> host, Option<Func<string, string?>> find)
        => Conversions.Present(entry.FileName)
            .Map<ExternalReference>(held => new ExternalReference.BitmapEntry(entry.Id, Some(held), Resolve(Some(held), None, host, find)));
}
