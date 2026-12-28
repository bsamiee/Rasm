using System.Globalization;
using System.Text.Json.Serialization.Metadata;
using Darkroom.Grading;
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
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LookLibrary {
    private static readonly StoreCodec<EffectChain> s_effects = EffectCatalog.Standard.Info;

    private readonly HashMap<Guid, Look> _byId;

    internal LookLibrary(Seq<Look> looks, bool hasStudioFolder) => (Looks, HasStudioFolder, _byId) =
        (looks, hasStudioFolder,
            toHashMap(looks.Map(static look => (look.Id, look))));

    public static LookLibrary Empty { get; } = new([], hasStudioFolder: false);
    public Seq<Look> Looks { get; }
    public bool HasStudioFolder { get; }
    public Seq<Look.Stack> Stacks => Looks.Choose(look => FindStack(look.Id))
        .Filter(static look => look.Place != LookPlace.Included || look.Basis.IsNone).Strict();
    public Seq<LookPlace> SavePlaces => HasStudioFolder ? [LookPlace.Document, LookPlace.Library, LookPlace.Studio] : [LookPlace.Document, LookPlace.Library];

    internal static Effect Basis(Option<Look.Stack> look, Effect effect) => look.Bind(held =>
        held.Effects.Find(effect.Id).Filter(own => own.Kind == effect.Kind)
        || held.Effects.Effects.Find(own => own.Kind == effect.Kind)).IfNone(effect.Kind.First);

    public Seq<Look.Single> Fitting(EffectKind kind) => Looks.Choose(look => look is Look.Single single && single.Effect.Kind == kind ? Some(single) : None);

    public Option<Look> Find(Guid id) => FindStack(id).Map<Look>(static look => look) || _byId.Find(id);

    public Option<Look.Stack> FindStack(Guid id) => FindStack(id, []);

    private Option<Look.Stack> FindStack(Guid id, HashSet<Guid> visited)
        => !visited.Contains(id) ? _byId.Find(id).Bind(look => look is Look.Stack stack ? Some(stack) : None)
            .Map(stack => stack.Basis.Bind(basis => FindStack(basis.Look, visited.Add(id))
                .Bind(source => new GradeChange(basis.Effects, stack.Effects).Over(source.Effects).ToOption()))
                .Map(effects => stack with { Effects = effects }).IfNone(stack)) : None;

    internal Seq<Look.Stack> Variations(Look.Stack look)
        => Looks.Choose(candidate => FindStack(candidate.Id)).Filter(candidate => candidate.Basis.Exists(basis => basis.Look == look.Id)).Strict();

    internal LookControls Controls(Look.Stack look) => new(look, Variations(look));

    public Option<Look.Stack> Matching(EffectChain stack) => Stacks.Find(look => look.Matches(stack));

    public Fin<EffectChain> Resolve(Option<Guid> viewLook, EffectChain docStack)
        => viewLook.Match(
            Some: id => FindStack(id).ToFin(Fault.Of(FinishingReason.MissingLook, id)).Bind(look => look.On(docStack)),
            None: () => docStack);

    public IO<EffectChain> Resolve(RhinoDoc doc, Option<Guid> viewLook, EffectChain docStack)
        => IO.lift(Resolve(viewLook, docStack)).Bind(grade => Ready(doc, grade).Map(_ => grade));

    public static IO<Unit> Ready(RhinoDoc doc, Look look)
        => IO.lift(look.Readable) >> Ready(doc, look.Needs);

    public static IO<Unit> Ready(RhinoDoc doc, EffectChain grade)
        => IO.lift(Look.ReadableGrade(grade)) >> Ready(doc, grade.Needs);

    private static IO<Unit> Ready(RhinoDoc doc, EffectNeeds needs)
        => when(!needs.Owners.IsEmpty, IO.lift(() => needs.Owners.Find(id => Wording.OwnerName(doc, id).IsNone)
                .Match<Fin<Unit>>(Some: id => Fault.Of(FinishingReason.LookOwner, id), None: static () => unit)).OnMainThread).As()
            >> when(!needs.Images.IsEmpty || !needs.Luts.IsEmpty, new StackRun(Some(doc), EffectChain.Empty).Files.Check(needs)).As();

    public static Fin<EffectChain> ForFrame(Look.Stack look, EffectChain current, GradedFrame frame)
        => from graded in look.On(current)
           let absent = graded.Needs.Guides.Filter(guide => !frame.Channels.Exists(channel => channel == guide.Channel)).Strict()
           from supported in Fault.Unless(absent.IsEmpty, FinishingReason.LookChannels, absent)
           select graded;

    // --- [READS]

    private static StateReading<Seq<PresetLocation<SavedLook>>> Locations { get; } = new(
        PlugInSettings.Stored.Read.Map(static settings => Seq<PresetLocation<SavedLook>>(
            new PresetLocation<SavedLook>.Stock(StandardLooks.Presets), new PresetLocation<SavedLook>.Document(RenderSettingsSource.Stored), new PresetLocation<SavedLook>.User())
            + settings.Looks.Map<PresetLocation<SavedLook>>(static folder => new PresetLocation<SavedLook>.Shared(folder)).ToSeq()),
        PlugInSettings.Stored.State.Changed);

    private static PresetLibrary<SavedLook> Saved { get; } = new(nameof(Looks),
        (JsonTypeInfo<SavedLook>)EffectCatalog.Standard.Info.Options.GetTypeInfo(typeof(SavedLook)), Locations, IO.lift(static () => DarkroomPlugIn.Now), version: 2);

    public static StateReading<LookLibrary> Of(RhinoDoc doc) => new(Read(doc), Saved.Of(Some(doc)).Changed);

    public static IO<LookLibrary> Read(RhinoDoc doc)
        => from locations in Locations.Read
           from presets in Saved.Of(Some(doc)).Read
           select new LookLibrary(presets.Choose(static preset => Look.Of(preset).ToOption()).Strict(),
               locations.Exists(static location => LookPlace.Of(location) == LookPlace.Studio));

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

    private static IO<Unit> Noticed((Option<Preset<SavedLook>> Before, Option<Preset<SavedLook>> After) change) {
        string message = (change.Before.Map(static held => held.Name), change.After.Map(static held => held.Name)) switch {
            ( { IsNone: true }, _) => "Notice.Look.ExternalAdd",
            (_, { IsNone: true }) => "Notice.Look.ExternalRem",
            var (before, after) => before == after ? "Notice.Look.ExternalUpd" : "Notice.Look.ExternalRen",
        };
        return (from preset in change.After || change.Before
                from location in preset.Location
                select (Preset: preset, Place: Wording.Place(LookPlace.Of(location), LocalText.Culture)))
            .Traverse(row => IO.lift(() => RhinoApp.WriteLine(Wording.Write(LocalText.Culture, message, ("name", (string)row.Preset.Name), ("place", row.Place)))) >> Unread(row.Preset))
            .As().Map(static _ => unit);
    }

    private static IO<Unit> Unread(Preset<SavedLook> preset)
        => Look.Of(preset).Match(Succ: static _ => unitIO, Fail: static error => IO.lift(() => Session.Failed(error)));

    // --- [EDITS]

    internal static IO<Unit> Edit(RhinoDoc doc, LookEdit edit, string name) {
        return from locations in Locations.Read
               from held in Saved.Of(Some(doc)).Read.Map(rows => rows.Find(row => row.Id == edit.Id))
               from written in edit switch {
                   LookEdit.Saved { Look: var look } =>
                       from drafted in IO.lift(look.Preset)
                       from location in IO.lift(Location(locations, look.Place))
                       from kept in Kept(doc, name, Saved.Save(Some(doc), held.IfNone(drafted) with { Name = drafted.Name, Value = drafted.Value, Location = Some(location) }, Some(name)))
                       select kept,
                   LookEdit.Updated { Effects: var effects } => Changed(edit, held, preset => preset.Value.Bind(saved =>
                           Fault.Unless(!saved.Single, FinishingReason.MissingLook, edit.Id).Map(_ => preset with { Value = saved with { Effects = effects } })))
                       .Bind(next => Kept(doc, name, Saved.Save(Some(doc), next, Some(name)))),
                   LookEdit.Arranged { Controls: var controls } => Changed(edit, held, preset => preset.Value.Map(saved => preset with { Value = saved with { Controls = controls } }))
                       .Bind(next => Saved.Save(Some(doc), next, Some(name))).Map(static _ => unit),
                   LookEdit.Renamed { Name: var named } => Changed(edit, held, preset => PresetName.Validated(named).Map(valid => preset with { Name = valid }))
                       .Bind(next => Saved.Save(Some(doc), next, Some(name))).Map(static _ => unit),
                   LookEdit.Moved { Place: var place } => Changed(edit, held, preset => Location(locations, place).Map(location => preset with { Location = Some(location) }))
                       .Bind(next => Saved.Save(Some(doc), next, Some(name))).Map(static _ => unit),
                   LookEdit.Deleted => Changed(edit, held, static preset => preset).Bind(preset => Saved.Delete(Some(doc), preset, Some(name))),
               }
               from told in IO.lift(() => RhinoApp.WriteLine(name)).OnMainThread
               select unit;

        static IO<Preset<SavedLook>> Changed(LookEdit edit, Option<Preset<SavedLook>> held, Func<Preset<SavedLook>, Fin<Preset<SavedLook>>> change)
            => IO.lift(held.ToFin(Fault.Of(FinishingReason.MissingLook, edit.Id)).Bind(change));
    }

    internal static IO<Unit> Import(RhinoDoc doc, FilePath path)
        => from location in Locations.Read.Bind(static locations => IO.lift(Location(locations, LookPlace.Document)))
           from stem in IO.lift(PresetName.Validated(Path.GetFileNameWithoutExtension(path.To())))
           let name = Wording.Write(LocalText.Culture, "Undo.Look.Kept", ("name", (string)stem))
           from effects in FilePublication.Read(path, s_effects)
               | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<EffectChain>.None))
           from kept in Kept(doc, name, effects.Match(
               Some: chain => Saved.Add(Some(doc), stem, location, new SavedLook(chain), Some(name)),
               None: () => Saved.Import(Some(doc), path, location, Some(name))))
           from told in IO.lift(() => RhinoApp.WriteLine(name)).OnMainThread
           select unit;

    internal static IO<Unit> Export(Look look, FilePath path) => IO.lift(look.Preset).Bind(preset => Saved.Export(preset, path));

    private static Fin<PresetLocation<SavedLook>> Location(Seq<PresetLocation<SavedLook>> locations, LookPlace place)
        => locations.Find(location => LookPlace.Of(location) == place).ToFin(Fault.Of(FinishingReason.NoStudioFolder, place));

    private static IO<Unit> Kept(RhinoDoc doc, string name, IO<Preset<SavedLook>> save)
        => Commits.Commit(doc, name,
            from saved in save
            from looks in Read(doc)
            from grade in DocumentGrade.Read(doc)
            from active in when(grade.ActiveLook != Some(saved.Id) && looks.FindStack(saved.Id).Exists(look => look.Matches(grade.Stack)),
                DocumentGrade.Of(doc).Write(new Commit<DocumentGrade>(name, held => held with { ActiveLook = Some(saved.Id) }))).As()
            select unit, redraw: Some<Redraw>(new Redraw.Silent())).Map(static _ => unit);

    // --- [APPLYING]

    public static IO<Unit> Apply(RhinoDoc doc, Look look, string commitName)
        => Apply(doc, look, commitName, None);

    public static IO<Unit> Apply(RhinoDoc doc, Look.Single look, Guid target, string commitName)
        => Apply(doc, look, commitName, Some(target));

    private static IO<Unit> Apply(RhinoDoc doc, Look look, string commitName, Option<Guid> target)
        => from opened in Opened(doc)
           from prepared in look switch {
               Look.Stack stack => Available(doc, stack),
               Look.Single => Ready(doc, look).Map(_ => (Look: look, Findings: Seq<string>())),
           }
           from written in (
               Opened(doc) >> DocumentGrade.Of(doc).Write(new Commit<DocumentGrade>(commitName, before => prepared.Look.On(before.Stack, target)
                   .Map(stack => new DocumentGrade(stack, look is Look.Stack ? Some(look.Id) : before.ActiveLook))))).OnMainThread
           from warned in when(!prepared.Findings.IsEmpty, IO.lift(() => prepared.Findings.Iter(resource =>
               RhinoApp.WriteLine(Wording.Write(LocalText.Culture, "Notice.Look.Resource", ("resource", resource))))).OnMainThread).As()
           select unit;

    private static IO<Unit> Opened(RhinoDoc doc)
        => IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Unavailable, doc.RuntimeSerialNumber)).OnMainThread;

    private static IO<(Look Look, Seq<string> Findings)> Available(RhinoDoc doc, Look.Stack look)
        => from readable in IO.lift(look.Readable)
           let needs = look.Needs
           let files = new StackRun(Some(doc), look.Effects).Files
           from owners in needs.Owners.IsEmpty ? IO.pure(Seq<Guid>()) :
               IO.lift(() => needs.Owners.Distinct().Filter(id => Wording.OwnerName(doc, id).IsNone).Strict()).OnMainThread
           from images in Missing(needs.Images, path => files.Resolve(path).Bind(files.Images.Read).Map(unit))
           from luts in Missing(needs.Luts, path => files.Resolve(path).Bind(files.Luts.Read).Map(unit))
           let absent = new EffectNeeds { Owners = owners, Images = images, Luts = luts }
           from usable in IO.lift(absent == EffectNeeds.None ? look.Effects :
               EffectChain.Validated(look.Effects.Effects.Map(effect => Available(effect.Needs, absent) ? effect : effect with { On = false }), look.Effects.Unread))
           select (Look: (Look)(look with { Effects = usable }), Findings: toSeq((images + luts).Distinct(StringComparer.Ordinal).Select(Path.GetFileName)
               .OfType<string>()) + owners.Map(static id => id.ToString("D", CultureInfo.InvariantCulture)));

    private static bool Available(EffectNeeds needed, EffectNeeds absent)
        => !needed.Owners.Intersect(absent.Owners).Any()
            && !needed.Images.Intersect(absent.Images, StringComparer.Ordinal).Any()
            && !needed.Luts.Intersect(absent.Luts, StringComparer.Ordinal).Any();

    private static IO<Seq<string>> Missing(Seq<string> paths, Func<string, IO<Unit>> read)
        => toSeq(paths.Distinct(StringComparer.Ordinal)).MapM(path => read(path).Map(static _ => Option<string>.None)
                | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), _ => IO.pure(Some(path))))
            .Map(static rows => rows.Somes().Strict());
}
