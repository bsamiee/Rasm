using System.Globalization;
using Darkroom.Grading;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LookLibrary {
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
            Some: id => FindStack(id).ToFin(Fault.Of(DarkroomReason.MissingLook, id)).Bind(look => look.On(docStack)),
            None: () => docStack);

    public IO<EffectChain> Resolve(RhinoDoc doc, Option<Guid> viewLook, EffectChain docStack)
        => IO.lift(Resolve(viewLook, docStack)).Bind(grade => Ready(doc, grade).Map(_ => grade));

    public static IO<Unit> Ready(RhinoDoc doc, Look look)
        => IO.lift(look.Readable) >> Ready(doc, look.Needs);

    public static IO<Unit> Ready(RhinoDoc doc, EffectChain grade)
        => IO.lift(Look.ReadableGrade(grade)) >> Ready(doc, grade.Needs);

    private static IO<Unit> Ready(RhinoDoc doc, EffectNeeds needs)
        => when(!needs.Owners.IsEmpty, IO.lift(() => needs.Owners.Find(id => DarkroomWords.OwnerName(doc, id).IsNone)
                .Match<Fin<Unit>>(Some: id => Fault.Of(DarkroomReason.LookOwner, id), None: static () => unit)).OnMainThread).As()
            >> when(!needs.Images.IsEmpty || !needs.Luts.IsEmpty, new StackRun(Some(doc), EffectChain.Empty).Files.Check(needs)).As();

    public static Fin<EffectChain> ForFrame(Look.Stack look, EffectChain current, GradedFrame frame)
        => from graded in look.On(current)
           let absent = graded.Needs.Guides.Filter(guide => !frame.Channels.Exists(channel => channel == guide.Channel)).Strict()
           from supported in Fault.Unless(absent.IsEmpty, DarkroomReason.LookChannels, absent)
           select graded;

    public static Fin<LookLibrary> Validated(Seq<Look> looks, bool hasStudioFolder)
        => from included in looks.Traverse(static look => Fault.Unless(StandardLooks.Find(look.Id)
               .Match(Some: stock => stock == look, None: () => look.Place.Writable), DarkroomReason.Included, look.Id)).As()
           from named in looks.Filter(static look => look.Place.Writable).Traverse(static look =>
               Fault.Unless(!string.IsNullOrWhiteSpace(look.Name), RhinoReason.Unqualified, look.Name)).As()
           from studio in Fault.Unless(hasStudioFolder || !looks.Exists(static look => look.Place == LookPlace.Studio), DarkroomReason.NoStudioFolder, LookPlace.Studio)
           from unique in toSeq(looks.CountBy(static look => look.Id)).Find(static count => count.Value > 1)
               .Traverse(static count => Fin.Fail<Unit>(Fault.Of(DarkroomReason.Duplicate, count.Key))).As()
           from names in NamedLooks(looks)
           select new LookLibrary(looks.Strict(), hasStudioFolder);

    internal static Fin<Unit> NamedLooks(Seq<Look> looks)
        => toSeq(looks.Filter(static look => look.Place.Writable).CountBy(static look => (look.Place, look.Name)))
            .Find(static count => count.Value > 1)
            .Match<Fin<Unit>>(Some: static count => Fault.Of(DarkroomReason.Duplicate, count.Key), None: static () => unit);

    public Fin<LookLibrary> Applied(LookEdit edit) {
        Fin<Seq<Look>> changed = edit switch {
            LookEdit.Saved { Look: var look } =>
                from allowed in Fault.Unless(look.Place.Writable && StandardLooks.Find(look.Id).IsNone, DarkroomReason.Included, look.Id)
                select Looks.Filter(held => held.Id != look.Id).Add(look with { Name = look.Name.Trim() }),
            LookEdit.Updated { Look: var id, Effects: var effects } => Edited(id, held => held is Look.Stack target
                ? Some<Look>(target with { Effects = effects })
                : Fault.Of(DarkroomReason.MissingLook, id), DarkroomReason.MissingLook),
            LookEdit.Renamed { Look: var id, Name: var name } => Edited(id, held => Some(held with { Name = name.Trim() })),
            LookEdit.Moved { Look: var id, Place: var place } => Edited(id, held => Some(held with { Place = place })),
            LookEdit.Deleted { Look: var id } => Edited(id, static _ => Option<Look>.None),
        };
        return changed.Bind(looks => Validated(looks, HasStudioFolder));
    }

    private Fin<Seq<Look>> Edited(Guid id, Func<Look, Fin<Option<Look>>> change, DarkroomReason? missing = null)
        => from found in _byId.Find(id).ToFin(Fault.Of(missing ?? DarkroomReason.Missing, id))
           from allowed in Fault.Unless(found.Place.Writable, DarkroomReason.Included, id)
           from replaced in change(found)
           select Looks.Choose(look => look.Id == id ? replaced : Some(look));

    public static StateReading<LookLibrary> Of(RhinoDoc doc) => new(Read(doc), LookStorage.Changes(doc));

    public static IO<LookLibrary> Read(RhinoDoc doc) => LookStorage.Documented(doc).Bind(LookStorage.Collected);

    internal static IO<(LookLibrary Looks, DarkroomSnapshot Grade)> ReadWithGrade(RhinoDoc doc)
        => from current in RenderSettingsSource.Read(doc, static settings => {
            RenderSettingsSource source = new RenderSettingsSource.Detached(settings);
            return from grade in DarkroomSnapshot.Read(source)
                   from documented in LookStorage.Documented(source)
                   select (Grade: grade, Documented: documented);
        })
           from collected in LookStorage.Collected(current.Documented)
           select (Looks: collected, current.Grade);

    public static IO<Unit> Apply(RhinoDoc doc, Look look, string commitName)
        => Apply(doc, look, commitName, None);

    public static IO<Unit> Apply(RhinoDoc doc, Look.Single look, Guid target, string commitName)
        => Apply(doc, look, commitName, Some(target));

    private static IO<Unit> Apply(RhinoDoc doc, Look look, string commitName, Option<Guid> target)
        => from opened in LookStorage.OpenDocument(doc)
           from prepared in look switch {
               Look.Stack stack => Available(doc, stack),
               Look.Single => Ready(doc, look).Map(_ => (Look: look, Findings: Seq<string>())),
           }
           from written in (
               LookStorage.OpenDocument(doc) >> DarkroomSnapshot.Of(doc).Write(new Commit<DarkroomSnapshot>(commitName, before => prepared.Look.On(before.Stack, target)
                   .Map(stack => new DarkroomSnapshot(stack, look is Look.Stack ? Some(look.Id) : before.ActiveLook))))).OnMainThread
           from warned in when(!prepared.Findings.IsEmpty, IO.lift(() => prepared.Findings.Iter(resource =>
               RhinoApp.WriteLine(DarkroomWords.Write(LocalText.Culture, "Notice.Look.Resource", ("resource", resource))))).OnMainThread).As()
           select unit;

    private static IO<(Look Look, Seq<string> Findings)> Available(RhinoDoc doc, Look.Stack look)
        => from readable in IO.lift(look.Readable)
           let needs = look.Needs
           let files = new StackRun(Some(doc), look.Effects).Files
           from owners in needs.Owners.IsEmpty ? IO.pure(Seq<Guid>()) :
               IO.lift(() => needs.Owners.Distinct().Filter(id => DarkroomWords.OwnerName(doc, id).IsNone).Strict()).OnMainThread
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
