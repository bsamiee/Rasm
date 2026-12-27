using Rasm.Imaging.Files;
using Rasm.Imaging.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;

namespace MaterialStudio.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record TextureImport(HashMap<TextureType, FilePath> Slots) {
    private static readonly Domain<TextureType>.Offered s_roles = new(TextureType.None.Cons(MaterialTexture.Roles));

    internal static string Title(TextureType role)
        => role switch {
            TextureType.None => "Skip",
            TextureType.PBR_BaseColor => "Base color",
            TextureType.Bump => "Bump or normal",
            TextureType.Opacity => "Opacity",
            _ => StateShape.Worded(string.Join(' ', role.ToString().Split('_').Skip(1))),
        };

    internal static IO<Unit> Browse(MaterialCatalog catalog, bool add = false)
        => new ValueDialog<Seq<FilePath>>(LocalText.Of("Choose Texture Maps"), ValueKind.Files(new FileRules(FileChoice.Open)))
            .Ask(Some(catalog.Document)).Bind(files => Choose(catalog, files, add));

    internal static IO<Unit> Choose(MaterialCatalog catalog, Seq<FilePath> files, bool add = false)
        => files.Distinct().MapM(Images).Bind(sources => sources.Bind(identity).Distinct().Strict() switch {
            [] => unitIO,
            var images => MaterialBake.InBackground(TextureSet.Read(images.Map(static file => file.To()))).Bind(packed => packed.Match(
                Some: maps => MaterialBake.Import(maps).Bind(material => add
                    ? catalog.UpdateMaps(current => current.WithTextures(maps, material))
                    : catalog.Draft(new MaterialSample.Physical(material), files.Head.Map(static file => Path.GetFileNameWithoutExtension(file.To())))),
                None: () => MaterialsPanel.Interface.Ask(catalog.Document, Plan(images, add), chosen => chosen.Create(catalog, add)))),
        });

    private static IO<Seq<FilePath>> Images(FilePath file)
        => file.Extension.Exists(static extension => string.Equals(extension.Name, "zip", StringComparison.OrdinalIgnoreCase))
            ? IO.lift(static () => FolderPath.From(Path.Join(FileSettings.LocalProfileDataFolder, nameof(MaterialTexture)))).OnMainThread
                .Bind(folder => MaterialBake.InBackground(ImageFile.Extract(file, folder)))
            : IO.pure(Seq(file));

    private static Question<TextureImport> Plan(Seq<FilePath> files, bool add) {
        HashMap<TextureType, FilePath> offered = files.Fold(HashMap<TextureType, FilePath>(), static (slots, file) =>
            MaterialTexture.Suggest(file).Fold(slots, (current, role) => current.TryAdd(role, file)));
        TextureImport initial = new((files, offered.IsEmpty) switch {
            ([var file], true) => offered.Add(TextureType.PBR_BaseColor, file),
            _ => offered,
        });
        return new("Texture maps", initial, new Group<TextureImport>([
            Row.Show<TextureImport>("Channels", static plan => new View.Text(plan.Slots.Count switch {
                0 => "Choose a channel for each image to use.",
                1 => "One map selected. Choosing its channel again moves it to the new image.",
                var count => string.Create(LocalText.Culture, $"{count} maps selected. Each channel uses one image."),
            }) { Role = TypeRole.Note }),
            .. files.Map(static file => Row.Of<TextureImport, TextureType>(Path.GetFileName(file.To()),
                plan => Some(plan.Slots.AsIterable().ToSeq().Find(row => row.Value == file).Map(static row => row.Key).IfNone(TextureType.None)),
                (plan, role) => plan.Assigned(file, role),
                static _ => s_roles, Item.KeyOf(file.To())) with {
                Help = file.To(),
                Face = static (_, role) => new Item<TextureType>(Title(role)),
            })])) {
            Accept = add ? "Set maps" : "Make draft",
        };
    }

    private Fin<TextureImport> Assigned(FilePath file, TextureType role) {
        HashMap<TextureType, FilePath> remaining = Slots.Filter((_, path) => path != file);
        return this with { Slots = role is TextureType.None ? remaining : remaining.AddOrUpdate(role, file) };
    }

    private IO<Unit> Create(MaterialCatalog catalog, bool add)
        => Slots.IsEmpty switch {
            true => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(MaterialTexture))),
            false => MaterialTexture.Images(catalog.Document, Slots.AsIterable().ToSeq())
                .Bind(maps => add switch {
                    true => catalog.UpdateMaps(current => current.WithTextures(maps)),
                    false => IO.lift(static () => new PhysicalMaterial())
                        .Bind(material => catalog.Draft(new MaterialSample.Physical(material with { Textures = maps }))),
                }).OnMainThread,
        };
}
