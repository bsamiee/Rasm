using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Serialization.Metadata;
using Darkroom.Grading;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LookLibrary {
    private readonly HashMap<Guid, Look> _byId;

    internal LookLibrary(Seq<Look> saved, Seq<PresetLocation> places) {
        HashMap<Guid, Look> stored = toHashMap(saved.Map(static look => (look.Id, look)));
        (Places, Looks) = (places, saved.Map(look => look is Look.Stack stack ? Following(stack, []) : look).Strict());
        _byId = toHashMap(Looks.Map(static look => (look.Id, look)));

        Look.Stack Following(Look.Stack look, HashSet<Guid> passed)
            => (from basis in look.Basis
                let through = passed.Add(look.Id)
                where !through.Contains(basis.Look)
                from source in stored.Find(basis.Look).Bind(static held => held is Look.Stack stack ? Some(stack) : None)
                from effects in basis.Effects.Differences(look.Effects).Over(Following(source, through).Effects).ToOption()
                select look with { Effects = effects }).IfNone(look);
    }

    public static LookLibrary Empty { get; } = new([], []);
    public Seq<PresetLocation> Places { get; }
    public Seq<Look> Looks { get; }
    public Seq<Look.Stack> Stacks => toSeq(Looks.OfType<Look.Stack>()).Filter(static look => look.Location.IsSome || look.Basis.IsNone).Strict();

    internal static Effect Basis(Option<Look.Stack> look, Effect effect) => look.Bind(held =>
        held.Effects.Find(effect.Id).Filter(own => own.Kind == effect.Kind)
        || held.Effects.Effects.Find(own => own.Kind == effect.Kind)).IfNone(effect.Kind.First);

    public Seq<Look.Single> Fitting(EffectKind kind) => toSeq(Looks.OfType<Look.Single>()).Filter(look => look.Effect.Kind == kind);

    public Option<Look.Stack> FindStack(Guid id) => _byId.Find(id).Bind(static look => look is Look.Stack stack ? Some(stack) : None);

    internal LookControls Controls(Look.Stack look) => new(look, toSeq(Looks.OfType<Look.Stack>()).Filter(held => held.Basis.Exists(basis => basis.Look == look.Id)).Strict());

    public Option<Look.Stack> Matching(EffectChain stack) => Stacks.Find(look => look.Matches(stack));

    internal Option<Look.Stack> LookOf(DocumentGrade grade) => grade.ActiveLook.Match(Some: FindStack, None: () => Matching(grade.Stack));

    public Fin<EffectChain> Resolve(Option<Guid> viewLook, EffectChain docStack, Option<EffectChain> own = default)
        => own.Match(Some: Fin.Succ, None: () => viewLook.Match(
            Some: id => FindStack(id).ToFin(Fault.Of(FinishingReason.MissingLook, id)).Bind(look => look.On(docStack)),
            None: () => docStack));

    public IO<EffectChain> Resolve(RhinoDoc doc, QueuedRender entry, EffectChain docStack)
        => IO.lift(entry.Stack(this, docStack)).Bind(grade => Ready(doc, grade).Map(_ => grade));

    public static Fin<EffectChain> ForFrame(Look.Stack look, EffectChain current, GradedFrame frame)
        => from graded in look.On(current)
           let absent = toSeq(graded.Needs.Guides.AsEnumerable().Except(frame.Source.Roles)).Strict()
           from supported in Fault.Unless(absent.IsEmpty, FinishingReason.LookChannels, absent)
           select graded;

    // --- [READS]

    private static PresetLibrary<SavedLook> Saved { get; } = new(nameof(SavedLook),
        (JsonTypeInfo<SavedLook>)EffectCatalog.Standard.Info.Options.GetTypeInfo(typeof(SavedLook)), PlugInSettings.Locations, IO.lift(static () => DarkroomPlugIn.Now)) {
        Stock = StandardLooks.Presets,
    };

    public static StateReading<LookLibrary> Of(RhinoDoc doc) => new(Read(doc), Saved.Of(Some(doc)).Changed);

    public static IO<LookLibrary> Read(RhinoDoc doc)
        => from places in PlugInSettings.Locations.Read
           from presets in Saved.Of(Some(doc)).Read
           select new LookLibrary(presets.Choose(static preset => Look.Of(preset).ToOption()).Strict(), places);

    internal static IO<(LookLibrary Looks, DocumentGrade Grade)> ReadWithGrade(RhinoDoc doc)
        => from grade in DocumentGrade.Read(doc)
           from looks in Read(doc)
           select (Looks: looks, Grade: grade);

    internal static IO<Unit> Follow
        => from following in Saved.Follow
           from noticed in Saved.Changed.Within(static changes => changes.IterM(Noticed), Delivery.Posted)
           from presets in Saved.Of(None).Read
           from unread in presets.IterM(Unread)
           select unit;

    private static IO<Unit> Noticed((Option<PresetEntry<SavedLook>> Before, Option<PresetEntry<SavedLook>> After) change) {
        string message = (change.Before.Map(static held => held.Name), change.After.Map(static held => held.Name)) switch {
            ( { IsNone: true }, _) => "Notice.Look.ExternalAdd",
            (_, { IsNone: true }) => "Notice.Look.ExternalRem",
            var (before, after) => before == after ? "Notice.Look.ExternalUpd" : "Notice.Look.ExternalRen",
        };
        return (change.After || change.Before).ToSeq().IterM(preset => Notice.Tell(Wording.Write(LocalText.Culture, message,
            ("name", preset.Name), ("place", Wording.Place(preset.Location, LocalText.Culture)))) >> Unread(preset));
    }

    private static IO<Unit> Unread(PresetEntry<SavedLook> preset)
        => Look.Of(preset).Match(Succ: static _ => unitIO, Fail: static error => IO.lift(() => Session.Failed(error)));

    // --- [EDITS]

    internal static IO<Unit> Save(RhinoDoc doc, Look look) => Changed(doc, look.Id, _ => Some(look));

    internal static IO<Unit> Edit<TLook>(RhinoDoc doc, TLook look, Func<TLook, TLook> change) where TLook : Look
        => Changed(doc, look.Id, held => held.Bind(own => own is TLook stored ? Some<Look>(change(stored)) : None)
            .ToFin(Fault.Of(FinishingReason.MissingLook, look.Id)).Map(static next => Some(next)));

    internal static IO<Unit> Delete(RhinoDoc doc, Look look)
        => Changed(doc, look.Id, held => held.ToFin(Fault.Of(FinishingReason.MissingLook, look.Id)).Map(static _ => Option<Look>.None));

    private static IO<Unit> Changed(RhinoDoc doc, Guid id, Func<Option<Look>, Fin<Option<Look>>> change)
        => from held in Saved.Of(Some(doc)).Read.Map(rows => rows.Find(row => row.Id == id))
           let before = held.Bind(static preset => Look.Of(preset).ToOption())
           from after in IO.lift(change(before))
           from places in PlugInSettings.Locations.Read
           from placed in IO.lift(Fault.Unless(after.Bind(static look => look.Location).ForAll(location => places.Exists(place => place == location)), FinishingReason.NoStudioFolder, id))
           from subject in IO.lift((after || before).ToFin(Fault.Of(FinishingReason.MissingLook, id)))
           let said = Wording.Undo(subject, before, after.IsNone, LocalText.Culture)
           from written in after.Match(
               Some: look => IO.lift(look.Preset).Bind(drafted => Kept(doc, said,
                   Saved.Save(Some(doc), held.IfNone(drafted) with { Name = drafted.Name, Value = drafted.Value, Location = drafted.Location }, Some(said)),
                   regraded: look is Look.Stack next && !before.Exists(prior => prior is Look.Stack stored && stored.Effects == next.Effects))),
               None: () => held.ToSeq().IterM(preset => Saved.Delete(Some(doc), preset, Some(said))) >> Notice.Tell(said))
           select unit;

    internal static IO<Unit> Import(RhinoDoc doc, FilePath path) {
        string name = Path.GetFileNameWithoutExtension(path.To());
        string said = Wording.Write(LocalText.Culture, "Undo.Look.Kept", ("name", name));
        return from effects in FilePublication.Read<EffectChain>(path, EffectCatalog.Standard.Info)
                   | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<EffectChain>.None))
               from kept in Kept(doc, said, effects.Match(
                   Some: chain => Saved.Add(Some(doc), name, RenderSettingsSource.Stored, new SavedLook(chain), Some(said)),
                   None: () => Saved.Import(Some(doc), path, RenderSettingsSource.Stored, Some(said))), regraded: true)
               select unit;
    }

    internal static IO<Unit> Export(Look look, FilePath path) => IO.lift(look.Preset).Bind(preset => Saved.Export(preset, path));

    private static IO<Unit> Kept(RhinoDoc doc, string said, IO<PresetEntry<SavedLook>> save, bool regraded)
        => Commits.Commit(doc, said,
            from saved in save
            from current in ReadWithGrade(doc)
            from followed in when(regraded && current.Grade.ActiveLook != Some(saved.Id) && current.Looks.FindStack(saved.Id).Exists(look => look.Matches(current.Grade.Stack)),
                DocumentGrade.Of(doc).Write(new Commit<DocumentGrade>(said, held => held with { ActiveLook = Some(saved.Id) }))).As()
            from views in ViewList.Read(doc)
            let worn = toHashSet(current.Looks.FindStack(saved.Id).ToSeq().Bind(look => views.Entries.Filter(entry => entry.Grade.Exists(look.Matches)).Map(static entry => entry.Id)))
            from dressed in when(regraded && !worn.IsEmpty, ViewList.Of(doc).Write(new Commit<ViewList>(said, list => list with {
                Entries = list.Entries.Map(entry => worn.Contains(entry.Id) ? entry.Wearing(Some(saved.Id)) : entry).Strict(),
            }))).As()
            select unit, redraw: Some<Redraw>(new Redraw.Silent())) >> Notice.Tell(said);

    // --- [APPLYING]

    [Description("Gives a look to the grade a person works on, or to the document for every view that follows it")]
    public static IO<Unit> Apply(RhinoDoc doc, Look look, Option<Guid> target = default, bool everyView = false)
        => from live in Live(doc)
           from prepared in look switch {
               Look.Stack stack => Available(doc, stack),
               Look.Single single => Ready(doc, single.Effect.Needs).Map(_ => (Look: look, Missing: Seq<string>())),
           }
           from written in (Live(doc) >> (everyView ? DocumentGrade.Of(doc) : DocumentGrade.Worked(doc)).Write(new Commit<DocumentGrade>(
               Wording.Write(LocalText.Culture, "Undo.Look.Applied", ("name", look.DisplayName(LocalText.Culture))),
               before => prepared.Look.On(before.Stack, target).Map(stack => new DocumentGrade(stack, look is Look.Stack ? Some(look.Id) : before.ActiveLook))))).OnMainThread
           from warned in prepared.Missing.IterM(static resource => Notice.Tell(Wording.Write(LocalText.Culture, "Notice.Look.Resource", ("resource", resource))))
           select unit;

    private static IO<Unit> Live(RhinoDoc doc) => IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Unavailable, doc.RuntimeSerialNumber)).OnMainThread;

    public static IO<Unit> Ready(RhinoDoc doc, EffectChain grade) => IO.lift(grade.Readable) >> Ready(doc, grade.Needs);

    internal static IO<Unit> Ready(RhinoDoc doc, EffectNeeds needs)
        => from absent in Absent(doc, needs)
           from owned in IO.lift(absent.Head.Match<Fin<Unit>>(Some: static id => Fault.Of(FinishingReason.LookOwner, id), None: static () => unit))
           from read in unless(needs.Images.IsEmpty && needs.Luts.IsEmpty && needs.Clips.IsEmpty, new StackRun(Some(doc), EffectChain.Empty).Files.Check(needs)).As()
           select unit;

    private static IO<(Look Look, Seq<string> Missing)> Available(RhinoDoc doc, Look.Stack look)
        => from readable in IO.lift(look.Effects.Readable)
           let files = new StackRun(Some(doc), look.Effects).Files
           from effects in look.Effects.Effects.MapM(effect =>
               from owners in Absent(doc, effect.Needs)
               from paths in (effect.Needs.Images.Map(path => (Path: path, Read: files.Resolve(path).Bind(files.Images.Read).Map(unit)))
                       + effect.Needs.Luts.Map(path => (Path: path, Read: files.Resolve(path).Bind(files.Luts.Read).Map(unit)))
                       + effect.Needs.Clips.Map(path => (Path: path, Read: files.Resolve(path).Bind(files.Clips.Read).Map(unit))))
                   .ChooseM(static file => file.Read.Map(static _ => Option<string>.None)
                       | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), _ => IO.pure(Some(Path.GetFileName(file.Path)))))
               let missing = (paths + owners.Map(static id => id.ToString("D", CultureInfo.InvariantCulture))).Strict()
               select (Effect: missing.IsEmpty ? effect : effect with { On = false }, Missing: missing))
           from usable in IO.lift(effects.ForAll(static row => row.Missing.IsEmpty)
               ? look.Effects : EffectChain.Validated(effects.Map(static row => row.Effect), look.Effects.Unread))
           select (Look: (Look)(look with { Effects = usable }), Missing: effects.Bind(static row => row.Missing).Distinct().Strict());

    private static IO<Seq<Guid>> Absent(RhinoDoc doc, EffectNeeds needs)
        => IO.lift(() => needs.Owners.Filter(id => Wording.OwnerName(doc, id).IsNone).Strict()).OnMainThread;
}
