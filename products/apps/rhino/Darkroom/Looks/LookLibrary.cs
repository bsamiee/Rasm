using System.Globalization;
using System.Text.Json;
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
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Telemetry;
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
    internal sealed record Stack(Guid Id, string Name, LookPlace Place, EffectChain Effects) : Look(Id, Name, Place);
    internal sealed record Single(Guid Id, string Name, LookPlace Place, Effect Effect) : Look(Id, Name, Place);

    public Seq<string> ReferencedFiles() => Entries.Bind(Files).Distinct();

    public Fin<EffectChain> On(EffectChain stack, Seq<string> missing = default) {
        Option<Option<DisplayDevice>> device = Optional(stack.Effects.OfType<Effect<ImageFormation>>().FirstOrDefault()).Map(static effect => effect.State.Device);
        return this switch {
            Stack saved => EffectChain.Validated(saved.Effects.Effects.Map(effect => Prepared(effect, device, missing)), saved.Effects.Unread),
            Single { Effect: var effect } => stack.Effects.Find(held => held.Kind.StateType == effect.Kind.StateType).Match(
                Some: held => stack.Applied(new EffectEdit.Replace(Prepared(effect.Replacing(held), device, missing))),
                None: () => stack.Applied(new EffectEdit.Insert(Prepared(effect, device, missing)))),
        };
    }

    private Seq<Effect> Entries
        => this switch {
            Stack stack => stack.Effects.Effects,
            Single single => [single.Effect],
        };

    private static Seq<string> Files(Effect effect) => effect.Needs.Luts + effect.Needs.Images;

    private static Effect Prepared(Effect effect, Option<Option<DisplayDevice>> device, Seq<string> missing)
        => effect switch {
            Effect<ImageFormation> formation => formation with { State = formation.State with { Device = device.IfNone(formation.State.Device) } },
            _ => Files(effect).Exists(path => missing.Exists(file => string.Equals(file, path, StringComparison.Ordinal))) ? effect with { On = false } : effect,
        };
}

internal closed record LookEdit {
    internal sealed record Saved(Look Look) : LookEdit;
    internal sealed record Renamed(Guid Look, string Name) : LookEdit;
    internal sealed record Moved(Guid Look, LookPlace Place) : LookEdit;
    internal sealed record Deleted(Guid Look) : LookEdit;
}

// --- [LIBRARY] -------------------------------------------------------------------------

internal sealed record LookLibrary {
    private LookLibrary(Seq<Look> looks, bool hasStudioFolder) => (Looks, HasStudioFolder) = (looks, hasStudioFolder);

    public static LookLibrary Empty { get; } = new([], hasStudioFolder: false);
    public Seq<Look> Looks { get; }
    public bool HasStudioFolder { get; }
    public Seq<Look.Stack> Stacks => toSeq(Looks.OfType<Look.Stack>());
    public Seq<LookPlace> SavePlaces => HasStudioFolder ? [LookPlace.Document, LookPlace.Library, LookPlace.Studio] : [LookPlace.Document, LookPlace.Library];

    public Seq<Look.Single> Fitting(EffectKind kind) => toSeq(Looks.OfType<Look.Single>()).Filter(look => look.Effect.Kind.StateType == kind.StateType);

    public Option<Look> Find(Guid id) => Looks.Find(look => look.Id == id);

    public Option<Look.Stack> Matching(EffectChain stack)
        => Stacks.Find(look => look.Effects.Unread == stack.Unread
            && look.Effects.Effects.Select(static effect => effect.Id).SequenceEqual(stack.Effects.Select(static effect => effect.Id))
            && look.On(stack).ToOption().Exists(applied => applied.Effects == stack.Effects));

    public EffectChain Resolve(Option<Guid> viewLook, EffectChain docStack) => viewLook.Bind(Find).Bind(look => look.On(docStack).ToOption()).IfNone(docStack);

    public static Seq<string> MissingFiles(RhinoDoc doc, Look look)
        => look.ReferencedFiles().Filter(path => string.IsNullOrEmpty(Utilities.FindFile(doc, path, unpackFromBitmapTableIfNecessary: true))).Strict();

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
        DictionaryCodec.Of<Seq<StoredLook>>(nameof(Looks), 1, StoreCodec.Json<Seq<StoredLook>>(EffectCatalog.Standard.Info.Options));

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

    private static readonly Atom<long> s_edited = Atom(0L);
    private static readonly SemaphoreSlim s_gate = new(1, 1);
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
        => (from missing in IO.lift(() => MissingFiles(doc, look))
            from applied in Commits.Commit(doc, commitName,
                from before in DarkroomSnapshot.Read(doc)
                from stack in IO.lift(look.On(before.Stack, missing))
                let active = look is Look.Stack ? Some(look.Id) : before.ActiveLook
                from changed in new DarkroomSnapshot(stack, active).Write(doc)
                select unit, echo: true)
            from refreshed in s_edited.SwapIO(static ticks => ticks + 1)
            from warned in IO.lift(() => missing.Iter(static path => RhinoApp.WriteLine(DarkroomWords.Write(LocalText.Culture,
                "Notice.Look.MissingFile", ("file", Path.GetFileName(path))))))
            select unit).OnMainThread;

    public static IO<Unit> Edit(RhinoDoc doc, LookEdit edit, string commitName)
        => Written(doc, new(commitName, library => library.Applied(edit)), edit is LookEdit.Saved { Look: Look.Stack stack } ? Some(stack) : None);

    private static Source<Unit> Documents(RhinoDoc doc)
        => (DocumentEvents.PropertiesChanged.In(doc).Signal + DocumentEvents.UndoRedone.In(doc).Signal + HostEvent.Of(s_edited).Signal).Feed;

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
            | @catch(static error => error.IsExpected && !error.IsCancellation, static error => IO.lift(() => {
                Session.Failed(error);
                return Option<(string Key, Revision Revision, Look Look)>.None;
            }));

    // --- [EDITS]

    private static IO<Unit> Written(RhinoDoc doc, Commit<LookLibrary> commit, Option<Look.Stack> kept = default)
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
            from active in kept.Traverse(look => DarkroomSnapshot.Read(doc)
                .Map(snapshot => look.Effects == snapshot.Stack && snapshot.ActiveLook != Some(look.Id) ? Some(look.Id) : None)).As()
            let activate = active.Bind(static id => id)
            let tracked = documentedChange || activate.IsSome
            from published in rows.MapM(row => Publish(row.Tier, row.Files, next.Looks.Filter(look => changed.Contains(look.Id) && look.Place == row.Place)))
            from committed in when(tracked, Commits.Commit(doc, commit.Name,
                from written in when(documentedChange, RenderSettingsSource.Dictionary(doc).Save(s_document, prepared)).As()
                from selected in activate.Traverse(id => RenderSettingsSource.Dictionary(doc).Save(DarkroomSnapshot.Active, Some(id))).As()
                select unit, echo: true).Map(unit)).As()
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
            from first in Scopes.Owned(Watching(notify))
            from watched in atomIO(first)
            from live in Scopes.Changed(() => watching.Value, value => watching.Swap(_ => value), value: true)
            from settings in DarkroomSettings.Stored.Changed(_ => (
                from prior in watched.ValueIO
                from released in prior.Release
                from next in Scopes.Owned(Watching(notify))
                from replaced in watched.SwapIO(_ => next)
                from notified in notify
                select notified).Scoped(Some(scope)))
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
                | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error)).Map(_ => Reduced.Continue(prior)))))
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
        => use(IO.liftAsync(env => s_gate.WaitAsync(env.Token).ToUnit()), static _ => IO.lift(() => ignore(s_gate.Release())).Uninterrupted)
            .Bind(_ => work).Bracket();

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
