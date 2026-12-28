using MaterialStudio.Editing;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Views;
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
    private static FileExtension WeavingExtension { get; } = FileExtension.Named("wif").ThrowIfFail();

    private static readonly Seq<MaterialFormat> s_surfaces = MaterialFormat.Listed.Filter(static format => format is not (MaterialExr or TextureSet)).Strict();

    // --- [OPENING]

    private static bool Matches(FilePath file, FileExtension extension)
        => file.Extension.Exists(held => string.Equals(held.Name, extension.Name, StringComparison.OrdinalIgnoreCase));

    private static IO<Seq<(string Name, IO<RenderContent> Content, Option<MaterialAppearance> Appearance)>> Opened(RhinoDoc doc, FilePath file) {
        string stem = Path.GetFileNameWithoutExtension(file.To());
        return (Matches(file, LibraryExtension), s_surfaces.Find(format => format.Holds(file.To()))) switch {
            (true, _) => IO.pure(Seq((stem, Contents.Create(doc, new ContentSource.Library(file)), Option<MaterialAppearance>.None))),
            (_, { IsSome: true } format) => format.Traverse(held => MaterialBake.InBackground(held.Read(file.To()))).As().Bind(read =>
                read.IfNone([]).MapM(material => from surface in MaterialBake.Import(material.Maps, Some(doc))
                                                 from told in unless(material.Unread.IsEmpty, Notice.Tell($"{material.Name}: {string.Join(", ", material.Unread)} could not be read")).As()
                                                 select Stated(material.Name, surface))),
            _ => MaterialFinish.Open(file).Map(finish => Seq(Stated(stem, finish))),
        };

        (string, IO<RenderContent>, Option<MaterialAppearance>) Stated(string name, MaterialAppearance appearance)
            => (name, appearance.Create(doc, Some(name)).Map(static material => (RenderContent)material), Some(appearance));
    }

    internal static Fin<IO<Unit>> Dropped(StudioState state, Seq<FileSystemInfo> files)
        => files.Traverse(static file => FilePath.From(file.FullName)).As().Map(paths => Import(state, paths));

    private static IO<Unit> Browse(StudioState state)
        => StockDialog.Files("Open Materials", new FileRules(FileChoice.Open) {
            Kinds = [("Materials", [DesignExtension.To(), LibraryExtension.To(), WeavingExtension.To(), .. MaterialFormat.Listed.Bind(static format => format.Extensions)])],
        }, state.Document).Bind(paths => Import(state, paths));

    private static IO<Unit> Import(StudioState state, Seq<FilePath> paths) {
        (Seq<FilePath> materials, Seq<FilePath> textures) = paths.Partition(static file =>
            Matches(file, DesignExtension) || Matches(file, LibraryExtension) || Matches(file, WeavingExtension) || s_surfaces.Exists(format => format.Holds(file.To())));
        return (materials.Strict(), Weave(state)) switch {
            ([var only], { IsSome: true } woven) when Matches(only, WeavingExtension) => woven.Traverse(place => Rewoven(state, place, only)).As().Map(unit),
            (var opened, _) => Added(state.Document, opened),
        } >> TextureImport.Choose(state, textures);
    }

    private static IO<Unit> Added(RhinoDoc doc, Seq<FilePath> files)
        => files.MapM(file => Opened(doc, file)).Bind(opened => opened.Flatten().Strict() switch {
            [] => unitIO,
            [{ Appearance.IsSome: true } only] => only.Appearance.Traverse(appearance => StudioState.Draft(doc, appearance, Some(only.Name))).As().Map(unit),
            var rows => (from materials in rows.MapM(static row => Contents.Pending(row.Content))
                         from added in Contents.Attach(doc, materials)
                         select materials.Choose(static content => Optional(content as RenderMaterial)).Map(static material => material.Id).Strict())
                .Bracket().Bind(materials => materials.Head.Map(id => StudioState.Open(doc, new Subject.Stored(id))).IfNone(unitIO)).OnMainThread,
        });

    // --- [WEAVES]

    private static Option<string> Weave(StudioState state)
        => state.Finish.Bind(static finish => finish.Design.Controls<material_weave>().Choose(static weave => weave.Place.ToOption()).Last);

    private static IO<Unit> Rewoven(StudioState state, string place, FilePath file)
        => from text in IO.liftAsync(env => File.ReadAllTextAsync(file.To(), env.Token))
           from woven in StudioState.Source(state.Document).Write(new Commit<StudioState>($"Weave {Path.GetFileNameWithoutExtension(file.To())}", held =>
               held.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Bind(finish => finish.Design.Edit(MaterialEdit.Weave(place, text)).Map(design => held.With(finish with { Design = design })))) {
               Selection = Some(HashSet(state.Identity)),
           })
           select woven;

    private static IO<Unit> Saved(StudioState state, string place)
        => from finish in IO.lift(state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))))
           from text in IO.lift(() => finish.Design.WeavingFile(place))
           from file in Ask(state.Document, FileChoice.Save, "Save Weaving File", WeavingExtension.To())
           from saved in FilePublication.Write(file, stream => IO.lift(() => stream.Write(System.Text.Encoding.UTF8.GetBytes(text))), durability: Durability.Atomic)
           select unit;

    // --- [QUESTIONS]

    internal static IO<FilePath> Ask(RhinoDoc doc, FileChoice choice, string title, params Seq<string> extensions)
        => StockDialog.File(title, new FileRules(choice) { Kinds = [(title, extensions)] }, doc);

    internal static Fin<IO<Unit>> Formed(StudioState state, Func<MaterialFinish, IO<Unit>> run)
        => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(run);

    internal static Fin<IO<Unit>> OnTarget(StudioState state, Func<StudioState, MaterialFinish, MaterialTarget, IO<Unit>> run)
        => (state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))), state.Reach.Target(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))))
            .Apply((finish, target) => run(state, finish, target)).As();

    // --- [MAPS]

    internal static IO<Option<MaterialBake>> LastFormed(StudioState state)
        => IO.lift(() => state.Held.Entry.Bind(entry => Optional(state.Document.RenderMaterials.Find(entry.Id) as DesignMaterial)).Bind(static held => held.Shown)).OnMainThread;

    internal static FinishMaps Formerly(MaterialBake bake) => new(bake.Identity, (_, properties) => bake.Maps(properties));

    internal static IO<(FinishMaps Source, bool Former)> Maps(StudioState state, MaterialFinish finish)
        => +(finish.Maps(Some(state.Document)).Map(static maps => (maps, false)) | @catch(static error => !error.IsCancellation, error => LastFormed(state).Bind(last => IO.lift(last.Map(static bake => (Formerly(bake), true)).ToFin(error)))));

    // --- [DESIGNS]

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

    // --- [MODEL]

    private static IO<RenderMaterial> Physical(StudioState state, MaterialFinish finish)
        => IO.lift(() => state.Held.Entry.Filter(_ => (state.Appearance, state.Name) == (state.Held.Appearance, state.Held.Name))
                .Bind(entry => Optional(state.Document.RenderMaterials.Find(entry.Id) as DesignMaterial))).OnMainThread
            .Bind(stored => stored.Match(
                Some: held => held.Physical(state.Document, RenderTexture.TextureGeneration.Allow),
                None: () => MaterialBake.Of(finish, Some(state.Document)).Bind(bake => bake.Physical(state.Document, finish, state.Name))));

    internal static Fin<IO<Unit>> BakedCopy(StudioState state)
        => OnTarget(state, static (held, finish, target) => Contents.Pending(Physical(held, finish))
            .Bind(material => target.Assign(held.Document, new StoredMaterial(material)))
            .Bind(material => held.Bring(bench => bench.With(new Subject.Stored(material.Id)))).Bracket().OnMainThread);

    private static IO<Unit> Portable(RhinoDoc doc)
        => from designs in IO.lift(() => toSeq(doc.RenderMaterials).Filter(static material => material is DesignMaterial { Finish.IsSucc: true } or FormedMaterial { Finish.IsSucc: true }).Strict()).OnMainThread
           from replaced in (from baked in designs.MapM(material => Contents.Pending(Contents.Create(doc, new ContentSource.Physical(material))).Map(surface => (Material: material, Surface: surface)))
                             from committed in Commits.Commit(doc, "Make This Model Portable",
                                 baked.IterM(static row => Contents.Replace(row.Material, new ContentReplacement.With(row.Surface)).Map(static _ => unit)))
                             select unit).Bracket().OnMainThread
           from told in Notice.Tell($"{designs.Count} materials are now Physically Based.")
           select unit;

    private static IO<Unit> Environment(RhinoDoc doc)
        => (from file in Ask(doc, FileChoice.Open, "Use Lighting Environment", ".hdr", ImageFormat.Exr.Extension)
            from applied in Commits.Commit(doc, "Use Lighting Environment", Contents.Add(doc, Contents.Create(doc, new ContentSource.Panorama(file)))
                .Bind(environment => RenderSettingsSource.Edit(doc, RenderEnvironments.Throughout(environment.Id))), new Redraw.AllViews())
            select unit).OnMainThread;

    // --- [REPEATS]

    private static IO<Unit> Repeat(StudioState state, OfferedFile offered)
        => offered.Format.Match(
            None: () => Library(state.Document, Physical(state, offered.Finish)),
            Some: format => from file in Ask(state.Document, FileChoice.Save, $"Save {format.Name}", format.Written)
                            from saved in (format, offered.Finish.Width == offered.Finish.Formed && DesignMaterial.Forming.IsSucc) switch {
                                (MaterialExr, true) => Streamed(state.Document, offered.Finish, state.Bench.Delivery.Texels, file),
                                _ => Tiled(state, offered.Finish, format, file),
                            }
                            select saved);

    private static IO<Unit> Tiled(StudioState state, MaterialFinish finish, MaterialFormat format, FilePath file)
        => from read in Maps(state, finish)
           from extent in IO.lift(PixelExtent.Validated(state.Bench.Delivery.Texels, state.Bench.Delivery.Texels))
           from maps in MaterialBake.InBackground(read.Source.Read(extent, format.Properties))
           from laid in IO.lift(() => maps.At(finish.Width))
           from saved in MaterialBake.InBackground(format.Write(laid, file.To()))
           from told in when(read.Former, Notice.Tell(string.Create(LocalText.Culture, $"{Path.GetFileName(file.To())} holds the maps as they were last formed, {maps.Extent.Width:N0} pixels a side."))).As()
           select unit;

    private static IO<Unit> Streamed(RhinoDoc doc, MaterialFinish finish, int texels, FilePath file)
        => DesignMaterial.Resolve(finish.Design, doc).Bind(design => MaterialBake.InBackground(
            FilePublication.Write(file, stream => (finish with { Design = design }).Write(stream, texels), durability: Durability.Atomic)));

    // --- [OBJECTS]

    private static IO<Unit> OnObject(StudioState state, OfferedFile offered)
        => state.Selected.Map(static row => row.Target).Strict() switch {
            [var only] => Baked(state, offered, only),
            _ => Prompt.Of("Select an object or a face to bake its assigned textures", new ObjectRequest(SurfaceTarget.Shapes) {
                Scope = Some(SelectionScope.SubObjects),
                Filter = Some<GetObjectGeometryFilter>((_, _, component) => !component.IsSet || (state.Bench.Delivery.Side is BakeSide.Front && SurfaceTarget.IsFace(component))),
            }, rows => Baked(state, offered, new SurfaceTarget(rows[0].ObjectId, rows[0].GeometryComponentIndex))).Ask(state.Document),
        };

    private static IO<Unit> Baked(StudioState state, OfferedFile offered, SurfaceTarget target)
        => from format in IO.lift(offered.Format.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFormat))))
           from file in Ask(state.Document, FileChoice.Save, $"Save {format.Name}", format.Written)
           from read in new ObjectMaps(state.Bench.Delivery.Texels) { Face = state.Bench.Delivery.Side, Forming = Some(Building.Forming) }.Read(state.Document, target, format.Properties)
           from saved in MaterialBake.InBackground((format switch {
               GltfMaterials gltf => gltf with { Shape = read.Shape },
               UsdMaterials usd => usd with { Shape = read.Shape },
               _ => format,
           }).Write(read.Maps, file.To()))
           from faced in IO.lift(() => !target.Face.IsSet && state.Document.Objects.FindId(target.Object)?.HasSubobjectMaterials is true).OnMainThread
           from told in Notice.Tell($"{Path.GetFileName(file.To())} holds {(read.Shape.IsSome && format is GltfMaterials or UsdMaterials ? "this object at its place in the model, with its maps" : "the maps of this object, in its own texture space")}."
               + (faced ? " Materials set on its faces are left out. Select a face to bake it." : ""))
           select unit;

    // --- [CONTROLS]

    internal static Seq<Command<StudioState>> Sources { get; } = [
        Row.Run<StudioState>("Open…", static state => Browse(state)) with {
            Help = "A design, a Rhino material, a MaterialX, glTF or USD file, an EXR with every channel, a ZIP of maps, or a weaving file. A weaving file weaves the cloth in hand, or makes a new one.",
        },
        Row.Run<StudioState>("From Maps…", static state => TextureImport.Browse(state)) with { Help = "Make a Physically Based material from image files." },
        Row.Run<StudioState>("New Physically Based", static state => IO.lift(static () => new PhysicalMaterial())
            .Bind(material => StudioState.Draft(state.Document, material)).OnMainThread),
    ];

    internal static Seq<Group<StudioState>> Groups { get; } = [
        ViewCheck.Rows,
        BondDrawing.Rows,
        SampleSheet.Rows,
        new Group<StudioState>(
            Row.Run<StudioState>("Save Design", static state => Formed(state, finish => Save(state.Document, finish))) with {
                Shown = static state => state.Finish.IsSome,
                Help = "Every control and where its images are. How it lies on an object stays in the model.",
            },
            Row.Run<StudioState>("Save Rhino Material", static state => state.Held.Wearable(state.Document)
                .Bind(appearance => Library(state.Document, appearance.Create(state.Document, state.Name)))) with {
                Help = "Editable, with its images. Opening it needs Material Studio when it holds a design.",
            },
            Row.Run<StudioState>("Save Weaving File…", static state => Weave(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(material_weave))).Map(place => Saved(state, place))) with {
                Shown = static state => Weave(state).IsSome,
                Help = "The weave as a WIF file for looms and weaving programs: threading, tie-up, treadling, and the yarns. Fades, a figure and dyes along a yarn stay out of it.",
            }) { Name = "Design", Help = "The material itself, to go on editing.", Shown = static state => state.Appearance.IsSome },
        new Group<StudioState>(
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Texels) with {
                Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(1d)),
            }) with {
                Name = "Pixels per side",
                Presets = [("1K", 1_024), ("2K", 2_048), ("4K", 4_096), ("8K", 8_192)],
            },
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Profile) with {
                Domain = static _ => new Domain<TextureProfile>.Offered(toSeq(TextureProfile.Listed.Values.OrderBy(static profile => profile.Name, StringComparer.Ordinal)).Strict()),
            }) with {
                Name = "Texture packing",
                Face = static (_, profile) => new Item<TextureProfile>(profile.Name) { Note = Some(string.Join(", ", profile.Files.Map(static file => file.Suffix))) },
            },
            OfferedFile.Listed("Formats for a repeat", OfferedFile.Repeating, "Save…", Repeat)) {
            Name = "Repeating maps",
            Help = "One repeat at its placed width. What the building does to the material is left out.",
            Shown = static state => state.Finish.IsSome,
        },
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.Delivery.Side) with { Name = "Side" },
            OfferedFile.Listed("Formats for an object", OfferedFile.OfObject, "Bake…", OnObject)) {
            Name = "This object",
            Help = "The selected object with everything the building does to it. glTF and USD hold its mesh too. The maps fit that object alone.",
            Shown = static state => state.Finish.IsSome,
        },
        new Group<StudioState>(
            Row.Run<StudioState>("Make This Model Portable", static state => Portable(state.Document)) with {
                Shown = static state => toSeq(state.Document.RenderMaterials).Exists(static material => material is DesignMaterial or FormedMaterial),
                Help = "Bake every design to a Physically Based material with the maps it shows, as one undo. Walls with maps of their own keep those. Each keeps its source design.",
            },
            Row.Run<StudioState>("Light with an Image", static state => Environment(state.Document)) with {
                Help = "Use an HDR or EXR as the environment for background, skylight and reflections.",
            },
            Row.Run<StudioState>("Edit Environments", static state => new HostPanel(Rhino.UI.PanelIds.Environment).Show(state.Document))) { Name = "Model" },
    ];
}
