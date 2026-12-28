using System.Drawing;
using System.Text.Json;
using MaterialStudio.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Commands;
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
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Render;

namespace MaterialStudio.Delivery;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialFiles {
    private static FileExtension DesignExtension { get; } = FileExtension.Named("json").ThrowIfFail();
    private static FileExtension LibraryExtension { get; } = FileExtension.Named("rmtl").ThrowIfFail();
    private static FileExtension SurfaceExtension { get; } = FileExtension.Named("mtlx").ThrowIfFail();

    // --- [DESIGNS]

    private static IO<MaterialAppearance> Open(FilePath file)
        => MaterialBake.InBackground(Matches(file, SurfaceExtension)
            ? TextureSet.Read(file.To()).Bind(MaterialBake.Import).Map<MaterialAppearance>(static material => material)
            : IO.liftAsync(env => File.ReadAllTextAsync(file.To(), env.Token)).Bind(text => IO.lift(() =>
                MaterialDesign.From(text).Map<MaterialAppearance>(design => new MaterialFinish(design.At(file.Folder.To()))))));

    private static bool IsAppearance(FilePath file) => Matches(file, DesignExtension) || Matches(file, SurfaceExtension);

    private static bool Matches(FilePath file, FileExtension extension)
        => file.Extension.Exists(held => string.Equals(held.Name, extension.Name, StringComparison.OrdinalIgnoreCase));

    internal static Fin<IO<Unit>> Dropped(StudioState state, Seq<FileSystemInfo> files)
        => files.Traverse(static file => FilePath.From(file.FullName)).As().Map(paths => Import(state, paths));

    private static IO<Unit> Browse(StudioState state)
        => new ValueDialog<Seq<FilePath>>(LocalText.Of("Open Materials"), ValueKind.Files(new FileRules(FileChoice.Open) {
            Kinds = [("Materials", [DesignExtension.To(), LibraryExtension.To(), SurfaceExtension.To(), Rasm.Imaging.Files.ImageFormat.Exr.Extension, ".zip"])],
        })).Ask(Some(state.Document)).Bind(paths => Import(state, paths));

    private static IO<Unit> Import(StudioState state, Seq<FilePath> paths) {
        (Seq<FilePath> materials, Seq<FilePath> textures) = paths.Partition(static file => IsAppearance(file) || Matches(file, LibraryExtension));
        return Added(state.Document, materials.Strict()) >> TextureImport.Choose(state, textures);
    }

    private static IO<Unit> Added(RhinoDoc doc, Seq<FilePath> files)
        => files switch {
            [] => unitIO,
            [var file] when IsAppearance(file) => Open(file).Bind(appearance => StudioState.Draft(doc, appearance, Some(Path.GetFileNameWithoutExtension(file.To())))),
            _ => (from materials in files.MapM(file => Contents.Pending(IsAppearance(file) switch {
                true => Open(file).Bind(appearance => appearance.Create(doc, Some(Path.GetFileNameWithoutExtension(file.To())))).Map(static material => (RenderContent)material),
                false => Contents.Create(doc, new ContentSource.Library(file)),
            }))
                  from added in Contents.Attach(doc, materials)
                  select materials.Choose(static content => Optional(content as RenderMaterial)).Map(static material => material.Id).Strict())
                .Bracket().Bind(materials => materials.Head.Map(id => StudioState.Open(doc, id)).IfNone(unitIO)).OnMainThread,
        };

    private static IO<FilePath> Ask(RhinoDoc doc, FileChoice choice, string title, params Seq<string> extensions)
        => new ValueDialog<FilePath>(LocalText.Of(title), ValueKind.File(new FileRules(choice) { Kinds = [(title, extensions)] })).Ask(Some(doc));

    private static IO<Unit> Save(RhinoDoc doc, MaterialFinish finish)
        => from file in Ask(doc, FileChoice.Save, "Save Design", DesignExtension.To())
           from design in IO.lift(() => finish.Design.Relocated(file.Folder.To(), path => DesignMaterial.FindAsset(doc, path))).OnMainThread
           from saved in FilePublication.Write(file, stream => IO.lift(() => stream.Write(System.Text.Encoding.UTF8.GetBytes(design.To()))), durability: Durability.Atomic)
           select unit;

    private static IO<Unit> Library(RhinoDoc doc, IO<RenderMaterial> content)
        => (from file in Ask(doc, FileChoice.Save, "Save Rhino Material", LibraryExtension.To())
            from material in Contents.Pending(content)
            from saved in Contents.Save(material, file)
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Environment(RhinoDoc doc)
        => (from file in Ask(doc, FileChoice.Open, "Use Lighting Environment", ".hdr", Rasm.Imaging.Files.ImageFormat.Exr.Extension)
            from environment in Contents.Pending((from image in use(() => new SimulatedTexture(doc) { Filename = file.To() })
                                                  from simulation in use(() => new SimulatedEnvironment { BackgroundImage = image, BackgroundProjection = SimulatedEnvironment.BackgroundProjections.Spherical })
                                                  from content in Contents.Create(doc, new ContentSource.Environment(simulation), Some(Path.GetFileNameWithoutExtension(file.To())))
                                                  select content).Bracket())
            from applied in Commits.Commit(doc, environment.Name,
                Contents.Attach(doc, environment) >> RenderSettingsSource.Edit(doc, RenderEnvironments.Throughout(environment.Id)), new Redraw.AllViews())
            select unit).Bracket().OnMainThread;

    // --- [MODEL]

    private static IO<RenderMaterial> Physical(RhinoDoc doc, MaterialFinish finish, Option<string> name)
        => MaterialBake.Of(finish, MaterialDetail.Resting, Some(doc)).Bind(bake => bake.Physical(doc, finish, name));

    internal static Fin<IO<Unit>> BakedCopy(StudioState state)
        => (state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))), state.Reach.Target(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))))
            .Apply((finish, target) => Contents.Pending(Physical(state.Document, finish, state.Name))
                .Bind(material => target.Assign(state.Document, new StoredMaterial(material)))
                .Bind(material => state.Bring(bench => bench.With(new Subject.Stored(material.Id)))).Bracket().OnMainThread).As();

    private static IO<Unit> Portable(RhinoDoc doc)
        => from designs in IO.lift(() => toSeq(doc.RenderMaterials).Choose(static material => Optional(material as DesignMaterial))
               .Choose(static material => material.Binding.Read().ToOption().Map(finish => (Material: material, Finish: finish))).Strict()).OnMainThread
           from replaced in (from baked in designs.MapM(row => Contents.Pending(Physical(doc, row.Finish, Some(row.Material.Name))).Map(surface => (row.Material, Surface: surface)))
                             from committed in Commits.Commit(doc, "Make This Model Portable",
                                 baked.IterM(static row => Contents.Replace(row.Material, new ContentReplacement.With(row.Surface)).Map(static _ => unit)))
                             select unit).Bracket().OnMainThread
           from told in CommandRun.Tell($"{designs.Count} materials are now Physically Based.")
           select unit;

    // --- [TILES]

    private static IO<MaterialMaps> Baked(RhinoDoc doc, MaterialFinish finish, int texels, TextureProfile profile)
        => from design in DesignMaterial.Resolve(finish.Design, doc)
           from library in IO.lift(design.Library)
           from maps in MaterialBake.InBackground(library.Baked(design, profile, texels, width: finish.Formed))
           select maps with { Span = finish.Width };

    private static IO<Unit> Archive(RhinoDoc doc, MaterialFinish finish, int texels)
        => from file in Ask(doc, FileChoice.Save, "Save All Channels", Rasm.Imaging.Files.ImageFormat.Exr.Extension)
           from design in DesignMaterial.Resolve(finish.Design, doc)
           from library in IO.lift(design.Library)
           from saved in MaterialBake.InBackground(FilePublication.Write(file,
               stream => library.Archive(design, stream, texels, span: finish.Width, width: finish.Formed), durability: Durability.Atomic))
           select unit;

    private static IO<Unit> Pack(RhinoDoc doc, MaterialFinish finish, int texels, TextureProfile profile)
        => from file in Ask(doc, FileChoice.Save, "Save MaterialX and Textures", SurfaceExtension.To())
           from maps in Baked(doc, finish, texels, profile)
           from saved in MaterialBake.InBackground(IO.lift(() => profile.Pack(maps)).Bind(set =>
               set.Written(file.Folder.To(), Path.GetFileNameWithoutExtension(file.To()))))
           select unit;

    private static IO<Unit> Zip(RhinoDoc doc, MaterialFinish finish, int texels)
        => from file in Ask(doc, FileChoice.Save, "Save Rhino Textures", ".zip")
           from maps in Baked(doc, finish, texels, TextureProfile.Separate)
           let stem = Path.GetFileNameWithoutExtension(file.To())
           from saved in MaterialBake.InBackground(IO.lift(() => TextureProfile.Separate.Pack(maps)).Bind(set =>
               FilePublication.Write(file, stream => set.Zip(stream, stem), durability: Durability.Atomic)))
           select unit;

    // --- [OBJECTS]

    private static IO<Unit> ObjectTextures(RhinoDoc doc, int texels, BakeSide side)
        => Prompt.Of("Select an object or a face to bake its assigned textures", new ObjectRequest(SurfaceTarget.Shapes) {
            Scope = Some(SelectionScope.SubObjects),
            Filter = Some<GetObjectGeometryFilter>((_, _, component) => !component.IsSet || (side is BakeSide.Front && SurfaceTarget.IsFace(component))),
        },
            rows => from found in Calls.Of(rows[0].Object)
                    let part = rows[0].GeometryComponentIndex
                    from material in new SurfaceTarget(found.Id, part).Material(doc, side)
                    from target in Ask(doc, FileChoice.Save, "Save Object Texture Manifest", DesignExtension.To())
                    from slots in Slots(material)
                    let bake = new TextureBake(new BakeSurface(found) { Material = Some(material) }, new Size(texels, texels), side) { AllowCancel = true }
                    from baked in Placed(bake, part, material, slots, target)
                    select unit).Ask(doc);

    private static IO<Seq<MaterialSlot>> Slots(RenderMaterial material)
        => material switch {
            DesignMaterial formed => from finish in IO.lift(formed.Binding.Read)
                                     from render in formed.Baked()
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

    // --- [CONTROLS]

    private static Fin<IO<Unit>> Formed(StudioState state, Func<MaterialFinish, IO<Unit>> run)
        => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(run);

    internal static Seq<Command<StudioState>> Sources { get; } = [
        Row.Run<StudioState>("Open…", static state => Browse(state)) with {
            Help = "A design, a Rhino material, a MaterialX set, an EXR with every channel, or a ZIP of maps.",
        },
        Row.Run<StudioState>("From Maps…", static state => TextureImport.Browse(state)) with { Help = "Make a Physically Based material from image files." },
        Row.Run<StudioState>("New Physically Based", static state => IO.lift(static () => new PhysicalMaterial())
            .Bind(material => StudioState.Draft(state.Document, material)).OnMainThread),
    ];

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            Row.Run<StudioState>("Save Design", static state => Formed(state, finish => Save(state.Document, finish))) with {
                Shown = static state => state.Finish.IsSome,
                Help = "Every control and where its images are. How it lies on an object stays in the model.",
            },
            Row.Run<StudioState>("Save Rhino Material", static state => state.Held.Wearable(state.Document)
                .Bind(appearance => Library(state.Document, appearance.Create(state.Document, state.Name)))) with {
                Help = "Editable, with its images. Opening it needs Material Studio when it holds a design.",
            },
            Row.Run<StudioState>("Save as Physically Based", static state => Formed(state, finish => Library(state.Document, Physical(state.Document, finish, state.Name)))) with {
                Shown = static state => state.Finish.IsSome,
                Help = "Baked, with its images. Opens in any Rhino.",
            }) { Name = "Material", Shown = static state => state.Appearance.IsSome },
        new Group<StudioState>(
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Texels) with {
                Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(1d)),
            }) with {
                Name = "Pixels per side",
                Presets = [("1K", 1024), ("2K", 2048), ("4K", 4096), ("8K", 8192)],
            },
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Profile) with {
                Domain = static _ => new Domain<TextureProfile>.Offered(toSeq(TextureProfile.Listed.Values.OrderBy(static profile => profile.Name, StringComparer.Ordinal)).Strict()),
            }) with {
                Name = "Texture packing",
                Face = static (_, profile) => new Item<TextureProfile>(profile.Name) { Note = Some(string.Join(", ", profile.Files.Map(static file => file.Suffix))) },
            },
            Row.Run<StudioState>("MaterialX and PNGs", static state => Formed(state, finish => Pack(state.Document, finish, state.Bench.Texels, state.Bench.Profile))),
            Row.Run<StudioState>("Every Channel in One EXR", static state => Formed(state, finish => Archive(state.Document, finish, state.Bench.Texels))),
            Row.Run<StudioState>("ZIP for Rhino", static state => Formed(state, finish => Zip(state.Document, finish, state.Bench.Texels))) with {
                Help = "One PNG per channel, as Rhino’s Create Physically Based Material from Texture Files reads them.",
            }) {
            Name = "Repeating maps",
            Help = "One repeat at its placed width. What the building does to the material is left out.",
            Shown = static state => state.Finish.IsSome,
        },
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.Side),
            Row.Run<StudioState>("Bake an Object", static state => ObjectTextures(state.Document, state.Bench.Texels, state.Bench.Side)) with {
                Help = "Pick an object or a face. Its material is baked in its own texture space, with a list of the files.",
            }) { Name = "Maps of an object" },
        new Group<StudioState>(
            Row.Run<StudioState>("Make This Model Portable", static state => Portable(state.Document)) with {
                Shown = static state => state.Materials.Exists(static entry => entry.Finish.IsSome),
                Help = "Bake every design to a Physically Based material, as one undo. Each keeps its source design.",
            },
            Row.Run<StudioState>("Light with an Image", static state => Environment(state.Document)) with {
                Help = "Use an HDR or EXR as the environment for background, skylight and reflections.",
            },
            Row.Run<StudioState>("Edit Environments", static state => new HostPanel(Rhino.UI.PanelIds.Environment).Show(state.Document))) { Name = "Model" },
    ];
}
