using System.Globalization;
using System.Text.Json;
using System.Threading.Channels;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.FileIO;
using Rhino.Render;

namespace Darkroom.Looks;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LookPlace {
    public static readonly LookPlace Included = new(nameof(Included));
    public static readonly LookPlace Document = new(nameof(Document));
    public static readonly LookPlace Library = new(nameof(Library));
    public static readonly LookPlace Studio = new(nameof(Studio));

    public bool Writable => this != Included;
}

internal closed record Look(Guid Id, string Name, LookPlace Place) {
    internal sealed record Stack(Guid Id, string Name, LookPlace Place, EffectChain Effects) : Look(Id, Name, Place) {
        internal bool Matches(EffectChain stack)
            => Effects == stack || Effects.Effects.Select(static effect => effect.Id).SequenceEqual(stack.Effects.Select(static effect => effect.Id))
                && On(stack).ToOption().Exists(applied => JsonElement.DeepEquals(
                    JsonSerializer.SerializeToElement(applied, EffectCatalog.Standard.Info), JsonSerializer.SerializeToElement(stack, EffectCatalog.Standard.Info)));
    }

    internal sealed record Single(Guid Id, string Name, LookPlace Place, Effect Effect) : Look(Id, Name, Place);

    public string DisplayName(CultureInfo culture)
        => this is Stack && Place == LookPlace.Included ? DarkroomWords.Write(culture, $"Look.Stock.{Name}") : Name;

    public Option<string> Description(CultureInfo culture)
        => Conversions.Present(this is Stack && Place == LookPlace.Included, Name)
            .Map(name => DarkroomWords.Write(culture, $"Look.Stock.{name}.Description"));

    public EffectNeeds Needs
        => this switch {
            Stack stack => stack.Effects.Needs,
            Single single => single.Effect.Needs,
        };

    internal Fin<Unit> Readable => this switch {
        Stack stack => stack.Effects.Unread.Find(static effect => effect.On && effect.Mix is not 0f)
            .Traverse(static effect => Fin.Fail<Unit>(effect.Reason)).As().Map(unit),
        Single => unit,
    };

    public Fin<EffectChain> On(EffectChain stack) {
        Option<Option<DisplayDevice>> device = Optional(stack.Effects.OfType<Effect<ImageFormation>>().FirstOrDefault()).Map(static effect => effect.State.Device);
        return this switch {
            Stack saved => Readable.Bind(_ => saved.Effects.Effects.OfType<Effect<ImageFormation>>().Any(formation =>
                    device.Exists(host => host != formation.State.Device))
                ? EffectChain.Validated(saved.Effects.Effects.Map(effect => Prepared(effect, device)), saved.Effects.Unread)
                : saved.Effects),
            Single { Effect: var effect } => stack.Effects.Find(held => held.Kind == effect.Kind).Match(
                Some: held => stack.Applied(new EffectEdit.Replace(Prepared(effect.Replacing(held), device))),
                None: () => stack.Applied(new EffectEdit.Insert(Prepared(effect, device)))),
        };
    }

    internal static Effect Prepared(Effect effect, Option<Option<DisplayDevice>> device)
        => effect switch {
            Effect<ImageFormation> formation => formation with { State = formation.State with { Device = device.IfNone(formation.State.Device) } },
            _ => effect,
        };
}

internal closed record LookEdit {
    internal sealed record Saved(Look Look) : LookEdit;
    internal sealed record Updated(Guid Look, EffectChain Effects) : LookEdit;
    internal sealed record Renamed(Guid Look, string Name) : LookEdit;
    internal sealed record Moved(Guid Look, LookPlace Place) : LookEdit;
    internal sealed record Deleted(Guid Look) : LookEdit;
}

// --- [LIBRARY] -------------------------------------------------------------------------

internal sealed record LookLibrary {
    private readonly HashMap<Guid, Look> _byId;

    private LookLibrary(Seq<Look> looks, bool hasStudioFolder) => (Looks, HasStudioFolder, Stacks, _byId) =
        (looks, hasStudioFolder, looks.Choose(static look => look is Look.Stack stack ? Some(stack) : None).Strict(),
            toHashMap(looks.Map(static look => (look.Id, look))));

    public static LookLibrary Empty { get; } = new([], hasStudioFolder: false);
    public Seq<Look> Looks { get; }
    public bool HasStudioFolder { get; }
    public Seq<Look.Stack> Stacks { get; }
    public Seq<LookPlace> SavePlaces => HasStudioFolder ? [LookPlace.Document, LookPlace.Library, LookPlace.Studio] : [LookPlace.Document, LookPlace.Library];

    public Seq<Look.Single> Fitting(EffectKind kind) => Looks.Choose(look => look is Look.Single single && single.Effect.Kind == kind ? Some(single) : None);

    public Option<Look> Find(Guid id) => _byId.Find(id);

    public Option<Look.Stack> FindStack(Guid id) => Find(id).Bind(static look => look is Look.Stack stack ? Some(stack) : None);

    public Option<Look.Stack> Matching(EffectChain stack) => Stacks.Find(look => look.Matches(stack));

    public Fin<EffectChain> Resolve(Option<Guid> viewLook, EffectChain docStack)
        => viewLook.Match(
            Some: id => FindStack(id).ToFin(Fault.Of(DarkroomReason.MissingLook, id)).Bind(look => look.On(docStack)),
            None: () => Fin.Succ(docStack));

    public IO<EffectChain> Resolve(RhinoDoc doc, Option<Guid> viewLook, EffectChain docStack)
        => viewLook.Match(
            Some: id => IO.lift(FindStack(id).ToFin(Fault.Of(DarkroomReason.MissingLook, id))).Bind(look => Ready(doc, look) >> IO.lift(look.On(docStack))),
            None: () => IO.pure(docStack));

    public static IO<Unit> Ready(RhinoDoc doc, Look look)
        => IO.lift(look.Readable) >> Assets(doc, look.Needs);

    private static IO<Unit> Assets(RhinoDoc doc, EffectNeeds needs)
        => (needs.Images.IsEmpty, needs.Luts.IsEmpty) switch {
            (true, true) => unitIO,
            _ => new StackRun(Some(doc), EffectChain.Empty).Files.Check(needs),
        };

    public static Fin<EffectChain> ForFrame(Look.Stack look, EffectChain current, GradedFrame frame)
        => from graded in look.On(current)
           let absent = graded.Needs.Guides.Filter(guide => !frame.Channels.Exists(channel => channel == guide.Channel)).Strict()
           from supported in Fault.Unless(absent.IsEmpty, DarkroomReason.LookChannels, absent)
           select graded;

    public static Fin<LookLibrary> Validated(Seq<Look> looks, bool hasStudioFolder)
        => from included in looks.Filter(static look => !look.Place.Writable || StandardLooks.All.Exists(stock => stock.Id == look.Id)).Traverse(static look =>
               Fault.Unless(StandardLooks.All.Exists(stock => stock == look), DarkroomReason.Included, look.Id)).As()
           from named in looks.Filter(static look => look.Place.Writable).Traverse(static look =>
               Fault.Unless(!string.IsNullOrWhiteSpace(look.Name), RhinoReason.Unqualified, look.Name)).As()
           from studio in Fault.Unless(hasStudioFolder || !looks.Exists(static look => look.Place == LookPlace.Studio), DarkroomReason.NoStudioFolder, LookPlace.Studio)
           from unique in toSeq(looks.CountBy(static look => look.Id)).Find(static count => count.Value > 1)
               .Traverse(static count => Fin.Fail<Unit>(Fault.Of(DarkroomReason.Duplicate, count.Key))).As()
           from names in toSeq(looks.Filter(static look => look.Place.Writable).CountBy(static look => (look.Place, look.Name)))
               .Find(static count => count.Value > 1)
               .Traverse(static count => Fin.Fail<Unit>(Fault.Of(DarkroomReason.Duplicate, count.Key))).As()
           select new LookLibrary(looks.Strict(), hasStudioFolder);

    public Fin<LookLibrary> Applied(params Seq<LookEdit> edits)
        => edits.FoldM(Looks, static (looks, edit) => edit switch {
            LookEdit.Saved { Look: var look } =>
                from allowed in Fault.Unless(look.Place.Writable && !StandardLooks.All.Exists(stock => stock.Id == look.Id), DarkroomReason.Included, look.Id)
                select looks.Filter(held => held.Id != look.Id).Add(look),
            LookEdit.Updated { Look: var id, Effects: var effects } => looks.Find(look => look.Id == id).ToFin(Fault.Of(DarkroomReason.MissingLook, id))
                .Bind(found => found is Look.Stack target
                    ? Edited(looks, id, _ => Some(target with { Effects = effects }))
                    : Fault.Of(DarkroomReason.MissingLook, id)),
            LookEdit.Renamed { Look: var id, Name: var name } => Edited(looks, id, held => Some(held with { Name = name })),
            LookEdit.Moved { Look: var id, Place: var place } => Edited(looks, id, held => Some(held with { Place = place })),
            LookEdit.Deleted { Look: var id } => Edited(looks, id, static _ => None),
        }).As().Bind(looks => Validated(looks, HasStudioFolder));

    private static Fin<Seq<Look>> Edited(Seq<Look> looks, Guid id, Func<Look, Option<Look>> change)
        => from found in looks.Find(look => look.Id == id).ToFin(Fault.Of(DarkroomReason.Missing, id))
           from allowed in Fault.Unless(found.Place.Writable, DarkroomReason.Included, id)
           select looks.Choose(look => look.Id == id ? change(look) : Some(look));

    // --- [STORAGE]

    private static readonly DictionaryCodec<Seq<StoredLook>> s_document =
        DictionaryCodec.Of(nameof(Looks), 1, StoreCodec.Json<Seq<StoredLook>>(EffectCatalog.Standard.Info.Options));

    private static readonly StoreCodec<StoredLook> s_file = StoreCodec.Json<StoredLook>(EffectCatalog.Standard.Info.Options);

    private static readonly StoreCodec<EffectChain> s_chain = EffectCatalog.Standard.Info;

    internal static IO<Look> Import(FilePath path)
        => from bytes in IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
           let encoded = new EncodedBytes(CodecKind.Json, bytes)
           from array in IO.lift(() => {
               Utf8JsonReader reader = new(bytes);
               return reader.Read() && reader.TokenType is JsonTokenType.StartArray;
           })
           let id = Guid.CreateVersion7()
           from look in IO.lift(array
               ? s_chain.Decode(encoded).Map<Look>(chain => new Look.Stack(id, Path.GetFileNameWithoutExtension(path.To()), LookPlace.Document, chain))
               : s_file.Decode(encoded).Bind(stored => (stored with { Id = id }).Placed(LookPlace.Document)))
           select look;

    internal static IO<Unit> Export(FilePath path, Look look)
        => IO.lift(StoredLook.From(look)).Bind(stored => FilePublication.Write(path, stored, s_file, FileWriteMode.CreateNew));

    private static readonly Atom<long> s_edited = Atom(0L);
    private static readonly Channel<Unit> s_gate = Channel.CreateBounded<Unit>(1);
    private static readonly Atom<HashMap<PresetTier.Stored, Seq<(string Key, Revision Revision, Look Look)>>> s_seen =
        Atom(HashMap<PresetTier.Stored, Seq<(string Key, Revision Revision, Look Look)>>());

    private static IO<Instant> Now => IO.lift(static () => DarkroomPlugIn.Now);

    private static IO<Seq<(LookPlace Place, PresetTier.Stored Tier)>> Tiers
        => from user in IO.lift(static () => Session.PlugIn.Bind(static plugIn => PresetTier.Folder(new SettingsLocation.User(plugIn), nameof(Looks))))
           from settings in DarkroomSettings.Stored.Read
           let studio = settings.Looks.Map(static folder => new PresetTier.Stored(new FolderAddress(folder), nameof(Looks)))
           select studio.Filter(tier => tier != user).Match(
               Some: tier => Seq((LookPlace.Library, user), (LookPlace.Studio, tier)),
               None: () => Seq((LookPlace.Library, user)));

    public static StateSource<LookLibrary> Of(RhinoDoc doc) {
        Atom<bool> watching = Atom(value: false);
        return new(
            Read: from tiers in Tiers
                  from documented in Documented(doc)
                  from cache in s_seen.ValueIO
                  from observed in watching.ValueIO
                  from files in tiers.MapM(row => (observed ? cache.Find(row.Tier) : None)
                      .Map(static rows => IO.pure(rows)).IfNone(() => Filed(row.Place, row.Tier)))
                  select Seq(Collected(tiers, documented, files.Flatten().Map(static row => row.Look))),
            Changed: Source.merge(Documents(doc), Noticed(watching).Feed),
            Write: commit => Written(doc, commit));
    }

    private static LookLibrary Collected(Seq<(LookPlace Place, PresetTier.Stored Tier)> tiers, Seq<Look> documented, Seq<Look> filed)
        => new(toSeq((StandardLooks.All + documented + filed).DistinctBy(static look => look.Id)).Strict(),
            tiers.Exists(static row => row.Place == LookPlace.Studio));

    public static StateSource<Option<Guid>> ActiveLook(RhinoDoc doc)
        => new(
            Read: RenderSettingsSource.Dictionary(doc).Load(DarkroomSnapshot.Active).Map(static value => Seq(value.IfNone(Option<Guid>.None))),
            Changed: Documents(doc),
            Write: commit => Commits.Commit(doc, commit.Name,
                from before in RenderSettingsSource.Dictionary(doc).Load(DarkroomSnapshot.Active)
                from after in IO.lift(commit.Change(before.IfNone(Option<Guid>.None)))
                from saved in RenderSettingsSource.Dictionary(doc).Save(DarkroomSnapshot.Active, after)
                select unit, echo: true).Map(unit) >> s_edited.SwapIO(static ticks => ticks + 1).Map(unit));

    public static IO<Unit> Apply(RhinoDoc doc, Look look, string commitName)
        => Ready(doc, look) >> DarkroomSnapshot.Of(doc).Write(new Commit<DarkroomSnapshot>(commitName, before => look.On(before.Stack)
            .Map(stack => new DarkroomSnapshot(stack, look is Look.Stack ? Some(look.Id) : before.ActiveLook))));

    public static IO<Unit> Apply(RhinoDoc doc, Look.Single look, Guid target, string commitName)
        => Ready(doc, look) >> StackEffect.Of<DarkroomEffect>(doc).Write(new Commit<EffectChain>(commitName, stack =>
            from held in stack.Find(target).ToFin(Fault.Of(DarkroomReason.Missing, target))
            from same in Fault.Unless(look.Effect.Kind == held.Kind, ImagingReason.Mismatch, held.Kind.Name)
            let replacing = Look.Prepared(look.Effect.Replacing(held), held is Effect<ImageFormation> formation ? Some(formation.State.Device) : None)
            from updated in stack.Applied(new EffectEdit.Replace(replacing))
            select updated));

    public static IO<Unit> Edit(RhinoDoc doc, LookEdit edit, string commitName)
        => Written(doc, new(commitName, library => library.Applied(edit)), edit switch {
            LookEdit.Saved { Look: Look.Stack stack } => Some(stack.Id),
            LookEdit.Updated { Look: var id } => Some(id),
            _ => None,
        });

    private static Source<Unit> Documents(RhinoDoc doc) => (EffectList.Changed(doc) + HostEvent.Of(s_edited).Signal()).Feed;

    private static IO<Seq<Look>> Documented(RenderSettingsSource source)
        => RenderSettingsSource.Dictionary(source).Load(s_document)
            .Bind(static stored => IO.lift(stored.IfNone([]).Traverse(static row => row.Placed(LookPlace.Document)).As()));

    private static IO<Seq<(string Key, Revision Revision, Look Look)>> Filed(LookPlace place, PresetTier.Stored tier)
        => tier.Address.Use(Now, store => store.Run(Document.List(tier.Collection))
            .Bind(rows => rows.MapM(row => Loaded(store, tier.Collection, row.Key, place))).Map(static looks => looks.Somes().Strict()));

    private static IO<Option<(string Key, Revision Revision, Look Look)>> Loaded(Rasm.Data.Store store, string collection, string key, LookPlace place)
        => store.Run(Document.Get(collection, key, s_file))
            .Bind(found => IO.lift(found.Present
                .Traverse(held => held.Value.Placed(place).Map(look => (held.Key, held.Revision, Look: look))).As()))
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static error => IO.lift(() => {
                Session.Failed(error);
                return Option<(string Key, Revision Revision, Look Look)>.None;
            }));

    // --- [EDITS]

    private static IO<Unit> Written(RhinoDoc doc, Commit<LookLibrary> commit, Option<Guid> kept = default)
        => Serialized(
            from tiers in Tiers
            from documented in Documented(doc)
            from rows in tiers.MapM(row => Filed(row.Place, row.Tier).Map(files => (row.Place, row.Tier, Files: files)))
            let current = Collected(tiers, documented, rows.Bind(static row => row.Files.Map(static file => file.Look)))
            from next in IO.lift(commit.Change(current).Bind(held => Validated(held.Looks, current.HasStudioFolder)))
            let changed = toHashSet(current.Looks.Filter(look => next.Find(look.Id) != Some(look)).Map(static look => look.Id)
                + next.Looks.Filter(look => current.Find(look.Id) != Some(look)).Map(static look => look.Id))
            let documents = next.Looks.Filter(static look => look.Place == LookPlace.Document)
            let documentedChange = documented != documents
            from prepared in IO.lift(documents.Traverse(StoredLook.From).As())
            from active in kept.Bind(next.Find).Bind(static look => look is Look.Stack stack ? Some(stack) : None)
                .Traverse(look => DarkroomSnapshot.Read(doc)
                    .Map(snapshot => snapshot.ActiveLook != Some(look.Id) && look.Matches(snapshot.Stack) ? Some(look.Id) : None)).As()
            let activate = active.Bind(static id => id)
            let tracked = documentedChange || activate.IsSome
            from published in rows.MapM(row => Publish(row.Tier, row.Files, next.Looks.Filter(look => changed.Contains(look.Id) && look.Place == row.Place)))
            from committed in when(tracked, Commits.Commit(doc, commit.Name,
                RenderSettingsSource.Edit(doc, Step.Write<RenderSettings>(settings => {
                    DictionaryOwner owner = DictionaryOwner.Of(IO.pure(settings));
                    return when(documentedChange, owner.Save(s_document, prepared)).As()
                        >> activate.Traverse(id => owner.Save(DarkroomSnapshot.Active, Some(id))).As().Map(unit);
                })), echo: true).Map(unit)).As()
            from cleaned in rows.MapM(row => row.Files.Filter(file => changed.Contains(file.Look.Id) && !next.Find(file.Look.Id).Exists(look => look.Place == row.Place))
                .MapM(file => next.Find(file.Look.Id).Filter(static look => look.Place == LookPlace.Document).Match(
                    Some: target => AfterSave(doc, row.Tier, file, target.Id),
                    None: () => Delete(row.Tier, file.Key, file.Revision))))
            from recorded in rows.MapM(row => Filed(row.Place, row.Tier).Bind(files => s_seen.SwapIO(held => held.AddOrUpdate(row.Tier, files))))
            from echoed in when(!tracked && !changed.IsEmpty, IO.lift(() => RhinoApp.WriteLine(commit.Name)).OnMainThread).As()
            from refreshed in s_edited.SwapIO(static ticks => ticks + 1)
            select unit);

    private static IO<Unit> Publish(PresetTier.Stored tier, Seq<(string Key, Revision Revision, Look Look)> prior, Seq<Look> wanted)
        => tier.Address.Use(Now, store => wanted.MapM(look => prior.Find(row => row.Look.Id == look.Id).Match(
            Some: row => row.Look == look ? unitIO : Put(store, tier.Collection, row.Key, look, new Precondition.Matching(row.Revision)),
            None: () => Put(store, tier.Collection, look.Id.ToString("N", CultureInfo.InvariantCulture), look, new Precondition.Absent()))).Map(unit));

    private static IO<Unit> Put(Rasm.Data.Store store, string collection, string key, Look look, Precondition condition)
        => IO.lift(StoredLook.From(look)).Bind(stored => store.Run(Document.Put(collection, key, stored, s_file, Some(condition)))).Map(unit);

    private static IO<Unit> Delete(PresetTier.Stored tier, string key, Revision revision)
        => tier.Address.Use(Now, store => store.Run(Document.Delete(tier.Collection, key, Some<Precondition>(new Precondition.Matching(revision))))).Map(unit);

    private static IO<Unit> AfterSave(RhinoDoc doc, PresetTier.Stored tier, (string Key, Revision Revision, Look Look) source, Guid target)
        => Scopes.Forked(Source.merge(
                DocumentEvents.Saved.In(doc).Choose(static save => save is { Automatic: false, Selected: false, State: var state, Destination: SaveDestination.Document document }
                    && state == Some(WriteState.Succeeded) ? Some(Some(document.Path)) : None).Feed,
                DocumentEvents.Closing.WithHeadless().In(doc).Feed.Map(static _ => Option<FilePath>.None))
            .ReduceIO(unit, (_, path) => path.Match(
                Some: file => Serialized(Published(file, target).Bind(saved => saved
                    ? (Delete(tier, source.Key, source.Revision) >> Filed(source.Look.Place, tier).Bind(rows => s_seen.SwapIO(held => held.AddOrUpdate(tier, rows))))
                        .Map(static _ => Reduced.Done(unit))
                    : IO.pure(Reduced.Continue(unit)))),
                None: static () => IO.pure(Reduced.Done(unit))))).Map(unit).Scoped();

    private static IO<bool> Published(FilePath file, Guid target)
        => use(IO.lift(() => Optional(File3dm.ReadSettings(file.To())).ToFin(Fault.Of(RhinoReason.Unreadable, file))))
            .Bind(archive => Documented(new RenderSettingsSource.Archive(archive)).Map(looks => looks.Exists(look => look.Id == target))).Bracket();

    // --- [OBSERVATION]

    private static HostEvent<Unit> Noticed(Atom<bool> watching)
        => new(nameof(LookLibrary), deliver =>
            from scope in IO.env
            let notify = IO.lift(() => deliver(unit))
            let watched = Ref(Option<Owned<Unit>>.None)
            let watch = Scopes.Replace(watched, Watching(notify))
            from first in watch
            from live in Scopes.Changed(() => watching.Value, value => watching.Swap(_ => value), value: true)
            from settings in DarkroomSettings.Stored.Changed(_ => (watch >> notify).Scoped(Some(scope)))
            select unit);

    private static IO<Unit> Watching(IO<Unit> notify)
        => Tiers.Bind(tiers => tiers.MapM(row =>
            from store in Scopes.Acquired(row.Tier.Address.Open(Now), static store => IO.liftVAsync(() => store.DisposeAsync().ToUnit()))
            from wanted in store.Run(ChangeNotice.Watch(row.Tier.Collection))
            from started in Serialized(
                from files in Filed(row.Place, row.Tier)
                from observed in s_seen.SwapIO(held => held.AddOrUpdate(row.Tier, files))
                select files)
            from watched in Scopes.Forked(wanted.ReduceIO(started, (prior, _) =>
                (from current in Serialized(Refreshed(row.Place, row.Tier))
                 from changed in when(prior != current, notify).As()
                 select Reduced.Continue(current))
                | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error)).Map(_ => Reduced.Continue(prior)))))
            select unit)).Map(unit);

    private static IO<Seq<(string Key, Revision Revision, Look Look)>> Refreshed(LookPlace place, PresetTier.Stored tier)
        => from current in Filed(place, tier)
           from before in s_seen.ValueIO
           let prior = before.Find(tier).IfNone([])
           from tracked in s_seen.SwapIO(held => held.AddOrUpdate(tier, current))
           from changes in IO.lift(() => WrittenNotices(place, prior, current)).OnMainThread
           select current;

    private static Unit WrittenNotices(LookPlace place, Seq<(string Key, Revision Revision, Look Look)> prior, Seq<(string Key, Revision Revision, Look Look)> current) {
        CultureInfo culture = LocalText.Culture;
        string location = DarkroomWords.Place(place, culture);
        HashMap<Guid, (string Key, Revision Revision, Look Look)> before = toHashMap(prior.Map(static row => (row.Look.Id, row)));
        HashMap<Guid, (string Key, Revision Revision, Look Look)> after = toHashMap(current.Map(static row => (row.Look.Id, row)));
        Seq<(string Message, string Name)> added = current.Filter(row => !before.ContainsKey(row.Look.Id)).Map(static row => ("Notice.Look.ExternalAdd", row.Look.Name));
        Seq<(string Message, string Name)> removed = prior.Filter(row => !after.ContainsKey(row.Look.Id)).Map(static row => ("Notice.Look.ExternalRem", row.Look.Name));
        Seq<(string Message, string Name)> changed = current.Choose(row =>
            from old in before.Find(row.Look.Id)
            let moved = !string.Equals(row.Key, old.Key, StringComparison.Ordinal)
            where moved || row.Revision != old.Revision
            let renamed = moved || !string.Equals(row.Look.Name, old.Look.Name, StringComparison.Ordinal)
            select (renamed ? "Notice.Look.ExternalRen" : "Notice.Look.ExternalUpd", row.Look.Name));
        return (removed + changed + added).Iter(notice => RhinoApp.WriteLine(DarkroomWords.Write(culture, notice.Message,
            ("name", notice.Name), ("place", location))));
    }

    private static IO<T> Serialized<T>(IO<T> work)
        => IO.env.Bind(scope => (IO.liftVAsync(() => s_gate.Writer.WriteAsync(unit, scope.Token).ToUnit())
            >> work.Bracket().Scoped(Some(scope)).Ensuring(IO.lift(static () => ignore(s_gate.Reader.TryRead(out _))))).Uninterrupted);

    // --- [WIRE_FORMAT]

    private sealed record StoredLook(Guid Id, string Name, bool Single, EffectChain Effects) {
        public static Fin<StoredLook> From(Look look)
            => look switch {
                Look.Stack stack => new StoredLook(look.Id, look.Name, Single: false, stack.Effects),
                Look.Single single => EffectChain.Validated([single.Effect]).Map(chain => new StoredLook(look.Id, look.Name, Single: true, chain)),
            };

        public Fin<Look> Placed(LookPlace place)
            => Single switch {
                true when Effects is { Effects: [var effect], Unread.IsEmpty: true } => new Look.Single(Id, Name, place, effect),
                true when Effects.Effects.IsEmpty => Fault.Of(DarkroomReason.Missing, Id),
                true => Fault.Of(DataReason.Invalid, Id),
                false => new Look.Stack(Id, Name, place, Effects),
            };
    }
}
