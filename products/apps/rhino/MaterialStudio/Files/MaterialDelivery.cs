using System.Drawing;
using System.Text.Json;
using MaterialStudio.Viewport;
using Rasm.Imaging.Materials;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia.Editing.Properties;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Render;

namespace MaterialStudio.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialDelivery {
    private static FileExtension DesignExtension { get; } = FileExtension.Named("json").ThrowIfFail();
    private static FileExtension LibraryExtension { get; } = FileExtension.Named("rmtl").ThrowIfFail();
    private static FileExtension SurfaceExtension { get; } = FileExtension.Named("mtlx").ThrowIfFail();

    // --- [DESIGNS]

    internal static IO<MaterialSample> Open(FilePath file)
        => MaterialBake.InBackground(Matches(file, SurfaceExtension)
            ? TextureSet.Read(file.To()).Bind(MaterialBake.Import).Map<MaterialSample>(static material => new MaterialSample.Physical(material))
            : IO.liftAsync(env => File.ReadAllTextAsync(file.To(), env.Token)).Bind(text => IO.lift(() =>
                MaterialDesign.From(text).Map<MaterialSample>(design => new MaterialSample.Formed(new MaterialFinish(design.At(file.Folder.To())))))));

    internal static bool IsSample(FilePath file) => Matches(file, DesignExtension) || Matches(file, SurfaceExtension);

    private static bool Matches(FilePath file, FileExtension extension)
        => file.Extension.Exists(held => string.Equals(held.Name, extension.Name, StringComparison.OrdinalIgnoreCase));

    internal static IO<Unit> Browse(MaterialCatalog catalog)
        => new ValueDialog<Seq<FilePath>>(LocalText.Of("Open Materials"), ValueKind.Files(new FileRules(FileChoice.Open) {
            Kinds = [("Materials", [DesignExtension.To(), LibraryExtension.To(), SurfaceExtension.To(), Rasm.Imaging.Files.ImageFile.Exr.Suffix, ".zip"])],
        })).Ask(Some(catalog.Document)).Bind(paths => Import(catalog, paths));

    internal static Fin<IO<Unit>> Dropped(MaterialCatalog catalog, Seq<FileSystemInfo> files)
        => files.Traverse(static file => FilePath.From(file.FullName)).As().Map(paths => Import(catalog, paths));

    private static IO<Unit> Import(MaterialCatalog catalog, Seq<FilePath> paths) {
        (Seq<FilePath> materials, Seq<FilePath> textures) = paths.Partition(static file => IsSample(file) || Matches(file, LibraryExtension));
        return catalog.Import(materials) >> TextureImport.Choose(catalog, textures);
    }

    private static IO<FilePath> Ask(RhinoDoc doc, FileChoice choice, string title, params Seq<string> extensions)
        => new ValueDialog<FilePath>(LocalText.Of(title), ValueKind.File(new FileRules(choice) { Kinds = [(title, extensions)] })).Ask(Some(doc));

    internal static IO<Unit> Save(RhinoDoc doc, MaterialFinish finish)
        => from file in Ask(doc, FileChoice.Save, "Save Design", DesignExtension.To())
           from design in IO.lift(() => finish.Design.Relocated(file.Folder.To(), path => MetalMaterial.FindAsset(doc, path))).OnMainThread
           from saved in FilePublication.Write(file, stream => IO.lift(() => stream.Write(System.Text.Encoding.UTF8.GetBytes(design.To()))), durability: Durability.Atomic)
           select unit;

    internal static IO<Unit> Library(RhinoDoc doc, IO<RenderMaterial> content)
        => (from file in Ask(doc, FileChoice.Save, "Save Rhino Material", LibraryExtension.To())
            from material in Contents.Pending(content)
            from saved in Contents.Save(material, file)
            select unit).Bracket().OnMainThread;

    internal static IO<Unit> Environment(RhinoDoc doc)
        => (from file in Ask(doc, FileChoice.Open, "Use Lighting Environment", ".hdr", Rasm.Imaging.Files.ImageFile.Exr.Suffix)
            from environment in Contents.Pending((from image in use(() => new SimulatedTexture(doc) { Filename = file.To() })
                                                  from simulation in use(() => new SimulatedEnvironment { BackgroundImage = image, BackgroundProjection = SimulatedEnvironment.BackgroundProjections.Spherical })
                                                  from content in Contents.Create(doc, new ContentSource.Environment(simulation), Some(Path.GetFileNameWithoutExtension(file.To())))
                                                  select content).Bracket())
            from applied in Commits.Commit(doc, environment.Name,
                Contents.Attach(doc, environment) >> RenderSettingsSource.Edit(doc, RenderEnvironments.Throughout(environment.Id)), new Redraw.AllViews())
            select unit).Bracket().OnMainThread;

    // --- [TILES]

    private static IO<MaterialMaps> Baked(RhinoDoc doc, MaterialFinish finish, int texels, TextureProfile profile)
        => from design in MetalMaterial.Resolve(finish.Design, doc)
           from library in IO.lift(design.Library)
           from maps in MaterialBake.InBackground(library.Baked(design, profile, texels, width: design.Width))
           select maps with { Span = finish.Width };

    internal static IO<Unit> Archive(RhinoDoc doc, MaterialFinish finish, int texels)
        => from file in Ask(doc, FileChoice.Save, "Save All Channels", Rasm.Imaging.Files.ImageFile.Exr.Suffix)
           from design in MetalMaterial.Resolve(finish.Design, doc)
           from library in IO.lift(design.Library)
           from saved in MaterialBake.InBackground(FilePublication.Write(file,
               stream => library.Archive(design, stream, texels, span: finish.Width, width: design.Width), durability: Durability.Atomic))
           select unit;

    internal static IO<Unit> Pack(RhinoDoc doc, MaterialFinish finish, int texels, TextureProfile profile)
        => from file in Ask(doc, FileChoice.Save, "Save MaterialX and Textures", SurfaceExtension.To())
           from maps in Baked(doc, finish, texels, profile)
           from saved in MaterialBake.InBackground(IO.lift(() => profile.Pack(maps)).Bind(set =>
               set.Written(file.Folder.To(), Path.GetFileNameWithoutExtension(file.To()))))
           select unit;

    internal static IO<Unit> Zip(RhinoDoc doc, MaterialFinish finish, int texels)
        => from file in Ask(doc, FileChoice.Save, "Save Rhino Textures", ".zip")
           from maps in Baked(doc, finish, texels, TextureProfile.Separate)
           let stem = Path.GetFileNameWithoutExtension(file.To())
           from saved in MaterialBake.InBackground(IO.lift(() => TextureProfile.Separate.Pack(maps)).Bind(set =>
               FilePublication.Write(file, stream => set.Zip(stream, stem), durability: Durability.Atomic)))
           select unit;

    // --- [OBJECTS]

    internal static IO<Unit> ObjectTextures(RhinoDoc doc, int texels, BakeSide side)
        => Prompt.Of("Select an object or a face to bake its assigned textures", new ObjectRequest(Placement.Surfaces) {
            Scope = Some(SelectionScope.SubObjects),
            Filter = Some<GetObjectGeometryFilter>((_, _, component) => !component.IsSet || (side is BakeSide.Front && Placement.Face(component))),
        },
            rows => from found in Calls.Of(rows[0].Object)
                    let part = rows[0].GeometryComponentIndex
                    from material in BakeSurface.Assigned(found, part, side)
                    from target in Ask(doc, FileChoice.Save, "Save Object Texture Manifest", DesignExtension.To())
                    from slots in Slots(material)
                    let bake = new TextureBake(new BakeSurface(found) { Material = Some(material) }, new Size(texels, texels), side) { AllowCancel = true }
                    from baked in Placed(bake, part, material, slots, target)
                    select unit).Ask(doc);

    private static IO<Seq<MaterialSlot>> Slots(RenderMaterial material)
        => material switch {
            MetalMaterial formed => from finish in IO.lift(formed.Binding.Read)
                                    from render in formed.Prepare()
                                    select render.SlotsFor(finish),
            _ => (from surface in Scopes.Acquired(Calls.Of(() => material.ToMaterial(RenderTexture.TextureGeneration.Allow)))
                  from textures in Scopes.Acquired(IO.lift(() => Conversions.Rows(surface.GetTextures())))
                  select textures.Filter(static texture => texture.Enabled).Map(static texture => texture.TextureType).Distinct()
                      .Map(static role => new MaterialSlot(role, [], Textured: true)).Strict()).Bracket().OnMainThread,
        };

    private static IO<Unit> Placed(TextureBake bake, ComponentIndex part, RenderMaterial material, Seq<MaterialSlot> slots, FilePath destination)
        => from images in slots.Filter(static slot => slot.Textured).MapM(slot => bake.Run(slot.Role).Bind(result => result switch {
            BakedTexture.Written { Path: var source } => IO.pure((slot.Role, Source: source)),
            BakedTexture.Canceled => IO.fail<(TextureType Role, FilePath Source)>(Errors.Cancelled),
            BakedTexture.Submitted => IO.fail<(TextureType Role, FilePath Source)>(Fault.Of(RhinoReason.Declined, slot.Role)),
        }))
           let stem = Path.GetFileNameWithoutExtension(destination.To())
           let files = images.Map(map => (map.Role, map.Source, Name: $"{stem}_{map.Role}{Path.GetExtension(map.Source.To())}")).Strict()
           from textures in IO.lift(files.Traverse(row => FilePath.From(Path.Join(destination.Folder.To(), row.Name)).Map(path =>
               (Target: path, Source: (BlobSource)new BlobSource.File(row.Source)))).As())
           let library = destination.With(LibraryExtension)
           let description = new {
               ObjectId = bake.Surface.Owner.Id,
               Component = new { Kind = part.ComponentIndexType.ToString(), part.Index },
               Material = Path.GetFileName(library.To()),
               Side = bake.Side.ToString(),
               Pixels = bake.Size.Width,
               Slots = slots.Select(slot => new {
                   Name = slot.Role.ToString(),
                   slot.Level,
                   Texture = Conversions.Unset(files.Find(row => row.Role == slot.Role).Map(static row => row.Name)),
               }),
           }
           let manifest = new BlobSource.Bytes(JsonSerializer.SerializeToUtf8Bytes(description))
           from saved in FilePublication.Together([
               .. textures,
               (library, new BlobSource.PathWriter(file => Contents.Save(material, file), library.Extension)),
               (destination, manifest),
           ], FileWriteMode.Overwrite)
           select unit;
}
