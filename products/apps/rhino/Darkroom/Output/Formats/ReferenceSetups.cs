using Darkroom.Grading;
using Darkroom.Looks;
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

namespace Darkroom.Output.Formats;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ReferenceSetups {
    private static StateReading<Seq<PresetLocation<ReferenceLighting>>> Locations { get; } = PlugInSettings.Locations(ReferencePreset.Items.Map(static preset =>
        new Preset<ReferenceLighting>(ContentKeys.Of(nameof(ReferencePreset), hash => hash.Text(preset.Title)).Id, PresetName.Validated(preset.Title).ThrowIfFail(), preset.Lighting)).Strict());

    private static PresetLibrary<ReferenceLighting> Saved { get; } =
        new(nameof(ReferenceSetups), ReferenceLighting.Json, Locations, IO.lift(static () => DarkroomPlugIn.Now));

    internal static CommandDefinition Command { get; } = new("DarkroomReference", static run => GradeCommands.Worked(run, "Command.Reference",
        ("Export", Choosing(run, static _ => true, static (command, setup) => IO.lift(setup.Value)
            .Bind(lighting => new OutputExport.Reference((string)setup.Name, lighting).Run(command.Document)))),
        ("Photograph", Photographed(run)),
        ("Draw", Drawn(run)),
        ("Import", from file in Filed(run.Document, FileChoice.Open, "Reference.Import", CodecKind.Json.Key)
                   from place in Placed(run.Document)
                   from kept in Kept(run.Document, Path.GetFileNameWithoutExtension(file.To()), said => Saved.Import(Some(run.Document), file, place, Some(said)))
                   select kept),
        ("Save", Choosing(run, static _ => true, static (command, setup) => IO.lift(setup.Value).Bind(lighting =>
            Filed(command.Document, FileChoice.Save, "Reference.Save", CodecKind.Json.Key).Bind(file => FilePublication.Write(file, lighting, ReferenceLighting.Json))))),
        ("Rename", Choosing(run, Writable, static (command, setup) => Named(command.Document, (string)setup.Name)
            .Bind(name => Kept(command.Document, (string)name, said => Saved.Save(Some(command.Document), setup with { Name = name }, Some(said)))))),
        ("Delete", Choosing(run, Writable, static (command, setup) => {
            string said = Said("Undo.Reference.Deleted", (string)setup.Name);
            return Saved.Delete(Some(command.Document), setup, Some(said)) >> Notice.Tell(said);
        }))));

    // --- [SETUPS]

    private static IO<Unit> Photographed(CommandRun run)
        => from file in Filed(run.Document, FileChoice.Open, "Reference.Photograph", [.. ImageFile.Extensions])
           from picture in ImageFile.Read(file.To())
           from lamps in Counted(run.Document, "Reference.Lamps", 8, 3)
           from lighting in IO.lift(() => ReferenceLighting.Of(picture, PictureRegion.Whole(picture.Extent), lamps))
           from kept in Added(run.Document, Path.GetFileNameWithoutExtension(file.To()), lighting)
           select kept;

    private static IO<Unit> Drawn(CommandRun run)
        => from held in GradeCommands.Chosen(run.Document, "Reference.Distribution", ReferenceDistribution.Items, static row => row.Title)
           from seed in Counted(run.Document, "Reference.Seed", int.MaxValue, 0)
           from kept in Added(run.Document, $"{held.Title} {seed}", held.Ranges.Drawn((uint)seed))
           select kept;

    private static IO<Unit> Added(RhinoDoc doc, string suggested, ReferenceLighting lighting)
        => from name in Named(doc, suggested)
           from place in Placed(doc)
           from kept in Kept(doc, (string)name, said => Saved.Add(Some(doc), name, place, lighting, Some(said)))
           select kept;

    private static IO<Unit> Kept(RhinoDoc doc, string name, Func<string, IO<Preset<ReferenceLighting>>> save) {
        string said = Said("Undo.Reference.Kept", name);
        return save(said).Bind(_ => Notice.Tell(said));
    }

    // --- [CHOICES]

    private static IO<Unit> Choosing(CommandRun run, Func<Preset<ReferenceLighting>, bool> offered, Func<CommandRun, Preset<ReferenceLighting>, IO<Unit>> act)
        => from setups in Saved.Of(Some(run.Document)).Read
           from setup in GradeCommands.Chosen(run.Document, "Command.WhichReference", setups.Filter(offered), static setup =>
               Wording.Write(LocalText.Culture, "Command.LookChoice", ("name", (string)setup.Name),
                   ("place", setup.Location.Map(static at => Wording.Place(LookPlace.Of(at), LocalText.Culture)).IfNone(""))))
           from done in act(run, setup)
           select done;

    private static bool Writable(Preset<ReferenceLighting> setup) => setup.Location.Exists(static at => LookPlace.Of(at).Writable);

    private static IO<PresetLocation<ReferenceLighting>> Placed(RhinoDoc doc)
        => from locations in Locations.Read
           from place in GradeCommands.Chosen(doc, "Command.Place", locations.Filter(static at => LookPlace.Of(at).Writable),
               static at => Wording.Place(LookPlace.Of(at), LocalText.Culture))
           select place;

    private static IO<PresetName> Named(RhinoDoc doc, string suggested)
        => Prompt.Of(Wording.Write(LocalText.Culture, "Reference.Name"), new ValueRequest<string>(new Domain<string>.Text(new TextRules())) {
            Default = Some(suggested),
            Entry = TextEntry.Literal,
        }).Ask(doc).Bind(static entered => IO.lift(PresetName.Validated(entered.Value)));

    private static IO<int> Counted(RhinoDoc doc, string prompt, int most, int usual)
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), new ValueRequest<int>(new Domain<int>.Measured(Scale.Count.Within(0d, most))) { Default = Some(usual) })
            .Ask(doc).Map(static entered => entered.Value);

    private static IO<FilePath> Filed(RhinoDoc doc, FileChoice choice, string prompt, params Seq<string> kinds)
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), new FileRequest(new FileRules(choice) {
            Kinds = [(Wording.Write(LocalText.Culture, prompt), kinds.Map(static kind => $".{kind.TrimStart('.')}"))],
        })).Ask(doc);

    private static string Said(string message, string name) => Wording.Write(LocalText.Culture, message, ("name", name));
}
