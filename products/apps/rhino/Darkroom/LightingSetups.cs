using System.ComponentModel;
using Darkroom.Grading;
using Darkroom.Output.Formats;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rhino;

namespace Darkroom;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A setup a person can choose, under its name and the other words it is found by")]
internal sealed record OfferedSetup(string Title, LightingSetup Setup) {
    [Description("Its name without the place it is kept in")] internal string Name { get; init; } = Title;
    internal bool Own { get; init; }
    internal Seq<string> Terms { get; init; }

    internal LightingSetup On(SetupSide side) => side.OtherSide ? Setup with { Mirrored = !Setup.Mirrored } : Setup;
}

[Description("Side of the subject a chosen setup stands on, that of its name or the other")]
internal sealed record SetupSide(bool OtherSide = false) {
    internal static string Caption => Wording.Write(LocalText.Culture, "Reference.OtherSide");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LightingSetups {
    private static PresetLibrary<LightingSetup> Saved { get; } =
        new("lighting-setups", LightingSetup.Json, PlugInSettings.Locations, IO.lift(static () => DarkroomPlugIn.Now)) {
            Stock = LightingSetup.Named.Map(static look => new PresetEntry<LightingSetup>(IdOf(look), look.Title, look.Value)).Strict(),
        };

    private static readonly HashMap<Guid, Seq<string>> s_terms = toHashMap(LightingSetup.Named.Map(static look => (IdOf(look), look.Synonyms)));

    private static Guid IdOf(Preset<LightingSetup> look) => ContentKeys.Of("lighting-setup", hash => hash.Text(look.Key)).Id;

    [Description("Every setup a model can be lit by, one's own and the stock ones, each under the name a person picks it by")]
    internal static IO<Seq<OfferedSetup>> Offered(RhinoDoc doc)
        => Saved.Of(Some(doc)).Read.Map(static setups => setups.Choose(static setup => setup.Value.ToOption().Map(held => new OfferedSetup(Named(setup), held) {
            Name = setup.Name, Own = setup.Location.IsSome, Terms = s_terms.Find(setup.Id).IfNone([]),
        })).Strict());

    [Description("Asks for one of the items, with a switch beside them that stands a setup on the other side of its subject")]
    internal static IO<(T Item, SetupSide Side)> Sided<T>(RhinoDoc doc, string prompt, Seq<T> items, Func<T, string> named) where T : notnull
        => new Stages<SetupSide, (T Item, SetupSide Side)>(new(), side => Prompt.Choose(Wording.Write(LocalText.Culture, prompt), items, named)
            .Bind(item => IO.pure(Next.Done<SetupSide, (T Item, SetupSide Side)>((item, side)))) with { TransparentCommands = false }) {
            Properties = static _ => [Property.Of(static (SetupSide side) => side.OtherSide) with { Name = SetupSide.Caption }],
        }.Ask(doc);

    internal static CommandDefinition Command { get; } = new("DarkroomReference", static run => GradeCommands.Worked(run, "Command.Reference",
        ("Picture", Standing(run, static (command, name, lighting) => new OutputExport.Reference(name, lighting).Run(command.Document))),
        ("FromPhotograph", from file in GradeCommands.Filed(run.Document, FileChoice.Open, "Reference.Photograph", "Reference.Photograph", [.. PictureFile.Extensions])
                           from picture in PictureFile.Read(file.To())
                           from lamps in Counted(run.Document, "Reference.Lamps", 8, 3)
                           from lighting in IO.lift(() => LightingSetup.Of(picture, PictureRegion.Whole(picture.Extent), lamps))
                           from kept in Added(run.Document, Path.GetFileNameWithoutExtension(file.To()), lighting)
                           select kept),
        ("Random", from held in GradeCommands.Chosen(run.Document, "Reference.Distribution", LightRigDistribution.Presets, static preset => preset.Title)
                   from seed in Counted(run.Document, "Reference.Seed", int.MaxValue, 0)
                   from kept in Added(run.Document, $"{held.Title} {seed}", held.Value.Drawn((uint)seed))
                   select kept),
        ("Import", from file in Setup(run.Document, FileChoice.Open, "Reference.Import")
                   from place in Placed(run.Document)
                   from kept in Kept(run.Document, Path.GetFileNameWithoutExtension(file.To()), said => Saved.Import(Some(run.Document), file, place, Some(said)))
                   select kept),
        ("Export", Standing(run, static (command, _, lighting) =>
            Setup(command.Document, FileChoice.Save, "Reference.Save").Bind(file => FilePublication.Write(file, lighting, LightingSetup.Json)))),
        ("Rename", Choosing(run, static (command, setup) => GradeCommands.Named(command.Document, Some(setup.Name), "Reference.Name")
            .Bind(name => Kept(command.Document, name, said => Saved.Save(Some(command.Document), setup with { Name = name }, Some(said)))))),
        ("Delete", Choosing(run, static (command, setup) => {
            string said = Said("Undo.Reference.Deleted", setup.Name);
            return Saved.Delete(Some(command.Document), setup, Some(said)) >> Notice.Tell(said);
        })))) { Refusal = GradeCommands.Refused };

    // --- [SETUPS]

    internal static IO<Unit> Added(RhinoDoc doc, string suggested, LightingSetup lighting)
        => from name in GradeCommands.Named(doc, Some(suggested), "Reference.Name")
           from place in Placed(doc)
           from kept in Kept(doc, name, said => Saved.Add(Some(doc), name, place, lighting, Some(said)))
           select kept;

    private static IO<Unit> Kept(RhinoDoc doc, string name, Func<string, IO<PresetEntry<LightingSetup>>> save) {
        string said = Said("Undo.Reference.Kept", name);
        return save(said).Bind(_ => Notice.Tell(said));
    }

    // --- [CHOICES]

    private static IO<Unit> Standing(CommandRun run, Func<CommandRun, string, LightingSetup, IO<Unit>> act)
        => from setups in Offered(run.Document)
           from held in Sided(run.Document, "Command.WhichReference", setups, static setup => setup.Title)
           from done in act(run, held.Item.Name, held.Item.On(held.Side))
           select done;

    private static IO<Unit> Choosing(CommandRun run, Func<CommandRun, PresetEntry<LightingSetup>, IO<Unit>> act)
        => from setups in Saved.Of(Some(run.Document)).Read
           from setup in GradeCommands.Chosen(run.Document, "Command.WhichReference", setups.Filter(static setup => setup.Location.IsSome), Named)
           from done in act(run, setup)
           select done;

    private static string Named(PresetEntry<LightingSetup> setup) => setup.Location.IsSome ? GradeCommands.Placed(setup.Name, setup.Location) : setup.Name;

    private static IO<PresetLocation> Placed(RhinoDoc doc)
        => from locations in PlugInSettings.Locations.Read
           from place in GradeCommands.Chosen(doc, "Command.Place", locations, static at => Wording.Place(at, LocalText.Culture))
           select place;

    private static IO<int> Counted(RhinoDoc doc, string prompt, int most, int usual)
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), new ValueRequest<int>(new Domain<int>.Measured(Scale.Count.Within(0d, most))) { Default = Some(usual) }).Ask(doc);

    private static IO<FilePath> Setup(RhinoDoc doc, FileChoice choice, string prompt) => GradeCommands.Filed(doc, choice, prompt, prompt, CodecKind.Json.Key);

    private static string Said(string message, string name) => Wording.Write(LocalText.Culture, message, ("name", name));
}
