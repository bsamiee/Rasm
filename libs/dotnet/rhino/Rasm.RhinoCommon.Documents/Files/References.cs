using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ReferenceOwner(ComponentIdentity, WorksessionModel);

public sealed record ExternalReference(Option<ReferenceOwner> Owner, Option<string> FullPath, Option<string> RelativePath, Option<FilePath> File) {
    public Option<TextureType> Slot { get; init; }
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

    private static Option<string> ResolvePath(Option<FilePath> host, Option<string> raw)
        => raw.Bind(value => {
            string normalized = value.Replace('\\', Path.DirectorySeparatorChar);
            return Path.IsPathFullyQualified(normalized)
                ? Some(normalized)
                : host.Bind(file => Try.lift(() => Path.GetFullPath(normalized, file.Folder)).ToOption());
        });

    // --- [READS]

    public static IO<Seq<ExternalReference>> Read(RhinoDoc doc, bool checkWorksessionUpdates = false)
        => IO.lift(() => {
            Search search = new(Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()), Some<Func<string, string?>>(doc.FindFile));
            return (search.Components(doc.InstanceDefinitions, doc.Materials, doc.Bitmaps)
                + Conversions.Rows(doc.Worksession.GetModels(checkWorksessionUpdates)).Choose(model => search.Locate(Some<ReferenceOwner>(model), model.Path))
                + Conversions.Rows(doc.GetEmbeddedFilesList(missingOnly: false)).Choose(path => search.Locate(None, path))
                + Conversions.Rows(doc.RenderTextures).Bind(texture => Conversions.Rows(texture.FilesToEmbed)
                    .Choose(path => search.Locate(Some<ReferenceOwner>(new ComponentIdentity(texture.Id, ModelComponentType.RenderContent)), path)))).Strict();
        }).OnMainThread;

    public static IO<Seq<ExternalReference>> Read(File3dm model, Option<FilePath> host = default, Option<Func<string, string?>> find = default)
        => IO.lift(() => {
            Search search = new(host, find);
            return (search.Components(model.AllInstanceDefinitions, model.AllMaterials, model.AllBitmaps)
                + Conversions.Rows(model.EmbeddedFiles).Choose(file => search.Locate(Some<ReferenceOwner>(ComponentIdentity.Of(file)), file.Filename))
                + Conversions.Rows(model.RenderTextures).Choose(texture => search.Locate(Some<ReferenceOwner>(ComponentIdentity.Of(texture)), texture.Filename))).Strict();
        });

    private sealed record Search(Option<FilePath> Host, Option<Func<string, string?>> Find) {
        internal Option<ExternalReference> Locate(Option<ReferenceOwner> owner, string? fullPath, string? relativePath = null) {
            Option<string> full = Conversions.Present(fullPath);
            Option<string> relative = Conversions.Present(relativePath);
            return Conversions.Present((full || relative).IsSome, new ExternalReference(owner, full, relative, Resolve(full, relative, Host, Find)));
        }

        internal Seq<ExternalReference> Components(IEnumerable<InstanceDefinitionGeometry> definitions, IEnumerable<Material> materials, IEnumerable<BitmapEntry> bitmaps)
            => Conversions.Rows(definitions).Filter(static row => row is { IsDeleted: false, IsLinkedType: true, IsReference: false })
                    .Choose(row => Locate(Some<ReferenceOwner>(ComponentIdentity.Of(row)), row.SourceArchive, row.SourceArchiveRelativePath))
                + Conversions.Rows(materials).Filter(static row => !row.IsDeleted).Bind(Textures)
                + Conversions.Rows(bitmaps).Filter(static row => !row.IsDeleted).Choose(row => Locate(Some<ReferenceOwner>(ComponentIdentity.Of(row)), row.FileName));

        private Seq<ExternalReference> Textures(Material material) {
            Texture[] textures = material.GetTextures();
            try {
                return Conversions.Rows(textures).Choose(texture => {
                    using FileReference reference = texture.FileReference;
                    return Locate(Some<ReferenceOwner>(ComponentIdentity.Of(material)), reference.FullPath is { Length: > 0 } full ? full : texture.FileName, reference.RelativePath)
                        .Map(found => found with { Slot = Some(texture.TextureType) });
                }).Strict();
            } finally {
                System.Array.ForEach(textures, static texture => texture?.Dispose());
            }
        }
    }
}

public static class Worksessions {
    public static IO<Seq<WorksessionModel>> Attach(RhinoDoc doc, params Seq<FilePath> models)
        => (from present in models.MapM(static model => model.Existing)
            from prior in IO.lift(() => toHashSet(Models(doc).Map(static model => model.SerialNumber)))
            let added = IO.lift(() => Models(doc).Filter(model => !prior.Contains(model.SerialNumber)).Strict())
            from attached in IO.lift(() => Calls.Each(present, (model, index) => Fault.Unless(doc.Worksession.Attach(model.To()), RhinoReason.Declined, model, index)))
                .Ensuring(outcome => when(outcome.IsFail, added.Bind(rows => unless(rows.IsEmpty,
                    Calls.Accepted(() => doc.Worksession.Detach(rows.Map(static model => model.SerialNumber))))).As()).As())
            from models in added
            select models).OnMainThread;

    private static Seq<WorksessionModel> Models(RhinoDoc doc) => Conversions.Rows(doc.Worksession.GetModels(checkForUpdates: false));

    public static IO<T> Use<T>(FilePath path, Func<WorksessionFile, IO<T>> body)
        => use(Archives.OffThread(path.Existing.Bind(static held => IO.lift(() => Optional(WorksessionFile.Read(held)).ToFin(Fault.Of(RhinoReason.Unreadable, held))))))
            .Bind(body)
            .Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<WorksessionFile, IO<T>> edit, Option<int> version = default) {
        Func<WorksessionFile, IO<T>> publish = file =>
            from value in edit(file)
            from bytes in Archives.OffThread(IO.lift(Fin<byte[]> () => Optional(file.ToByteArray(version.IfNone(WorksessionFile.CurrentVersion)))
                .Filter(static data => data.Length > 0).ToFin(Fault.Of(RhinoReason.Unwritable, (path, version)))))
            from published in FilePublication.Write(path, stream => IO.liftVAsync(environment => stream.WriteAsync(bytes, environment.Token).ToUnit()))
            select value;
        return IO.lift(Fault.Unless(version.ForAll(static value => value >= 0), RhinoReason.OutOfRange, version))
            .Bind(_ => Archives.OffThread(IO.lift(() => File.Exists(path))))
            .Bind(exists => exists ? Use(path, publish) : use(static () => new WorksessionFile()).Bind(publish).Bracket());
    }
}
