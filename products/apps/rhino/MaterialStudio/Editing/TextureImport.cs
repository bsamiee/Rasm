using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Files;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;

namespace MaterialStudio.Editing;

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

    internal static IO<Unit> Browse(StudioState state, bool add = false)
        => StockDialog.Files("Choose Texture Maps", new FileRules(FileChoice.Open), state.Document)
            .Bind(files => Choose(state, files, add));

    internal static IO<Unit> Choose(StudioState state, Seq<FilePath> files, bool add = false)
        => files.Distinct().MapM(file => Images(state.Document, file)).Bind(sources => sources.Bind(identity).Distinct().Strict() switch {
            [] => unitIO,
            var images => MaterialBake.InBackground(TextureSet.Match(images.Map(static file => file.To())).Bind(static matches => Converts(matches)
                    ? new TextureSet().Read(matches).Map(static read => read.Head) : IO.pure(Option<MaterialImport>.None))).Bind(read => read.Match(
                Some: import => import.AssumedWidth.Match(
                    Some: width => StudioPanel.Interface.Ask(state.Document, Sized(width), real => MaterialBake.InBackground(IO.lift(() => import.Maps.At(real))).Bind(maps => Laid(state, import.Name, maps, add))),
                    None: () => Laid(state, import.Name, import.Maps, add)),
                None: () => StudioPanel.Interface.Ask(state.Document, Plan(images, add), chosen => chosen.Create(state, add)))),
        });

    private static IO<Unit> Laid(StudioState state, string name, MaterialMaps maps, bool add)
        => MaterialBake.Import(maps, Some(state.Document)).Bind(material => add
            ? state.Mapped(current => current.WithTextures(maps, material)) : StudioState.Draft(state.Document, material, Some(name)));

    private static Question<UnitsNet.Length> Sized(UnitsNet.Length assumed)
        => new("Size of the images", assumed, new Group<UnitsNet.Length>(Row.Of<UnitsNet.Length, double>(
            "Repeat width", static width => Some(width.Meters.ToDouble()), static (_, meters) => UnitsNet.Length.FromMeters(Quantities.Exact(meters)),
            static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon))) with {
            Help = "The images don't say how wide they are. Their relief grows with the width.",
        })) { Accept = "Use Width" };

    private static bool Converts(Seq<TextureMatch> matches)
        => matches.ForAll(static match => match.File.IsSome) && matches.Exists(static match => match.Evidence is TextureEvidence.Stated
            || match.File.Exists(static file => file.Channels.Exists(static lane => lane.Inverted) || file.Channels.Map(static lane => lane.Channel.Property).Distinct().Count > 1));

    private static IO<Seq<FilePath>> Images(RhinoDoc doc, FilePath file)
        => file.Extension.Exists(static extension => string.Equals(extension.Name, "zip", StringComparison.OrdinalIgnoreCase))
            ? from model in IO.lift(() => Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption())).OnMainThread
              from folder in IO.lift(() => FolderPath.From(model.Match(
                  Some: static path => Path.Join(path.Folder.To(), $"{Path.GetFileNameWithoutExtension(path.To())} textures"),
                  None: static () => Path.Join(FileSettings.LocalProfileDataFolder, nameof(MaterialTexture))))).OnMainThread
              from images in MaterialBake.InBackground(ImageFile.Extract(file, folder))
              from told in when(model.IsNone, Notice.Tell($"This model has no file yet, so its images are in {folder.To()}")).As()
              select images
            : IO.pure(Seq(file));

    private static Question<TextureImport> Plan(Seq<FilePath> files, bool add) {
        HashMap<TextureType, FilePath> offered = files.Fold(HashMap<TextureType, FilePath>(), static (slots, file) =>
            MaterialSampling.Suggest(file).Fold(slots, (current, role) => current.TryAdd(role, file)));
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
            Accept = add ? "Set Maps" : "Make Material",
        };
    }

    private Fin<TextureImport> Assigned(FilePath file, TextureType role) {
        HashMap<TextureType, FilePath> remaining = Slots.Filter((_, path) => path != file);
        return this with { Slots = role is TextureType.None ? remaining : remaining.AddOrUpdate(role, file) };
    }

    private IO<Unit> Create(StudioState state, bool add)
        => Slots.IsEmpty switch {
            true => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(MaterialTexture))),
            false => MaterialTexture.Images(state.Document, Slots.AsIterable().ToSeq())
                .Bind(maps => add switch {
                    true => state.Mapped(current => current.WithTextures(maps)),
                    false => IO.lift(static () => new PhysicalMaterial())
                        .Bind(material => StudioState.Draft(state.Document, material with { Textures = maps })),
                }).OnMainThread,
        };
}
