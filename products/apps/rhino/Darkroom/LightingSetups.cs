using System.ComponentModel;
using Darkroom.Grading;
using Darkroom.Output.Formats;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LightingSetups {
    private static PresetLibrary<LightingSetup> Saved { get; } =
        new("lighting-setups", LightingSetup.Json, PlugInSettings.Locations, IO.lift(static () => DarkroomPlugIn.Now)) {
            Stock = LightingSetup.Presets.Map(static preset =>
                new Preset<LightingSetup>(ContentKeys.Of("lighting-setup", hash => hash.Text(preset.Key)).Id, preset.Title, preset.Value)).Strict(),
        };

    [Description("Every setup a model can be lit by, its own and the stock ones, each under the name a person picks it by")]
    internal static IO<Seq<(string Title, LightingSetup Setup)>> Offered(RhinoDoc doc)
        => Saved.Of(Some(doc)).Read.Map(static setups => setups.Choose(static setup => setup.Value.ToOption().Map(held => (Named(setup), held))).Strict());

    internal static CommandDefinition Command { get; } = new("DarkroomReference", static run => GradeCommands.Worked(run, "Command.Reference",
        ("Picture", Choosing(run, static _ => true, static (command, setup) => IO.lift(setup.Value)
            .Bind(lighting => new OutputExport.Reference(setup.Name, lighting).Run(command.Document)))),
        ("FromPhotograph", Photographed(run)),
        ("Random", Drawn(run)),
        ("Import", from file in Setup(run.Document, FileChoice.Open, "Reference.Import")
                   from place in Placed(run.Document)
                   from kept in Kept(run.Document, Path.GetFileNameWithoutExtension(file.To()), said => Saved.Import(Some(run.Document), file, place, Some(said)))
                   select kept),
        ("Export", Choosing(run, static _ => true, static (command, setup) => IO.lift(setup.Value).Bind(lighting =>
            Setup(command.Document, FileChoice.Save, "Reference.Save").Bind(file => FilePublication.Write(file, lighting, LightingSetup.Json))))),
        ("Rename", Choosing(run, Writable, static (command, setup) => GradeCommands.Named(command.Document, Some(setup.Name), "Reference.Name")
            .Bind(name => Kept(command.Document, name, said => Saved.Save(Some(command.Document), setup with { Name = name }, Some(said)))))),
        ("Delete", Choosing(run, Writable, static (command, setup) => {
            string said = Said("Undo.Reference.Deleted", setup.Name);
            return Saved.Delete(Some(command.Document), setup, Some(said)) >> Notice.Tell(said);
        })))) { Refusal = GradeCommands.Refused };

    // --- [SETUPS]

    private static IO<Unit> Photographed(CommandRun run)
        => from file in GradeCommands.Filed(run.Document, FileChoice.Open, "Reference.Photograph", "Reference.Photograph", [.. ImageFile.Extensions])
           from picture in ImageFile.Read(file.To())
           from lamps in Counted(run.Document, "Reference.Lamps", 8, 3)
           from lighting in IO.lift(() => ReferenceLighting.Of(picture, PictureRegion.Whole(picture.Extent), lamps))
           from kept in Added(run.Document, Path.GetFileNameWithoutExtension(file.To()), lighting)
           select kept;

    private static IO<Unit> Drawn(CommandRun run)
        => from held in GradeCommands.Chosen(run.Document, "Reference.Distribution", ReferenceDistribution.Presets, static preset => preset.Title)
           from seed in Counted(run.Document, "Reference.Seed", int.MaxValue, 0)
           from kept in Added(run.Document, $"{held.Title} {seed}", held.Value.Drawn((uint)seed))
           select kept;

    internal static IO<Unit> Added(RhinoDoc doc, string suggested, LightingSetup lighting)
        => from name in GradeCommands.Named(doc, Some(suggested), "Reference.Name")
           from place in Placed(doc)
           from kept in Kept(doc, name, said => Saved.Add(Some(doc), name, place, lighting, Some(said)))
           select kept;

    private static IO<Unit> Kept(RhinoDoc doc, string name, Func<string, IO<Preset<LightingSetup>>> save) {
        string said = Said("Undo.Reference.Kept", name);
        return save(said).Bind(_ => Notice.Tell(said));
    }

    // --- [CHOICES]

    private static IO<Unit> Choosing(CommandRun run, Func<Preset<LightingSetup>, bool> offered, Func<CommandRun, Preset<LightingSetup>, IO<Unit>> act)
        => from setups in Saved.Of(Some(run.Document)).Read
           from setup in GradeCommands.Chosen(run.Document, "Command.WhichReference", setups.Filter(offered), Named)
           from done in act(run, setup)
           select done;

    private static string Named(Preset<LightingSetup> setup) => setup.Location.IsSome ? GradeCommands.Placed(setup.Name, setup.Location) : setup.Name;

    private static bool Writable(Preset<LightingSetup> setup) => setup.Location.IsSome;

    private static IO<PresetLocation> Placed(RhinoDoc doc)
        => from locations in PlugInSettings.Locations.Read
           from place in GradeCommands.Chosen(doc, "Command.Place", locations, static at => Wording.Place(at, LocalText.Culture))
           select place;

    private static IO<int> Counted(RhinoDoc doc, string prompt, int most, int usual)
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), new ValueRequest<int>(new Domain<int>.Measured(Scale.Count.Within(0d, most))) { Default = Some(usual) })
            .Ask(doc).Map(static entered => entered.Value);

    private static IO<FilePath> Setup(RhinoDoc doc, FileChoice choice, string prompt) => GradeCommands.Filed(doc, choice, prompt, prompt, CodecKind.Json.Key);

    private static string Said(string message, string name) => Wording.Write(LocalText.Culture, message, ("name", name));
}
