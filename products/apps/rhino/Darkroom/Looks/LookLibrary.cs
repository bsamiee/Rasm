using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Threading.Channels;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging;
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
using Rasm.Telemetry;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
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
    private static readonly ConditionalWeakTable<EffectChain, Grade> s_grades = [];

    private sealed record Grade(JsonElement Value);

    private static Grade Encoded(EffectChain effects)
        => s_grades.GetValue(effects, static stack => new(JsonSerializer.SerializeToElement(stack, EffectCatalog.Standard.Info)));

    internal static bool SameGrade(EffectChain left, EffectChain right)
        => left == right || (left.Effects.Count == right.Effects.Count && left.Unread.Count == right.Unread.Count
            && left.Effects.Select(static effect => (effect.Id, effect.Kind.Id))
                .SequenceEqual(right.Effects.Select(static effect => (effect.Id, effect.Kind.Id)))
            && JsonElement.DeepEquals(Encoded(left).Value, Encoded(right).Value));

    internal sealed record Stack(Guid Id, string Name, LookPlace Place, EffectChain Effects) : Look(Id, Name, Place) {
        internal bool Matches(EffectChain stack)
            => Effects == stack || (Effects.Effects.Count == stack.Effects.Count
                && Effects.Effects.Select(static effect => effect.Id).SequenceEqual(stack.Effects.Select(static effect => effect.Id))
                && On(stack).ToOption().Exists(applied => SameGrade(applied, stack)));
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
        Stack stack => ReadableGrade(stack.Effects),
        Single => unit,
    };

    internal static Fin<Unit> ReadableGrade(EffectChain stack)
        => stack.Unread.Find(static effect => effect.On && effect.Mix is not 0f)
            .Match<Fin<Unit>>(Some: static effect => effect.Reason, None: static () => unit);

    public Fin<EffectChain> On(EffectChain stack)
        => On(stack, Optional(stack.Effects.OfType<Effect<ImageFormation>>().FirstOrDefault()).Map(static effect => effect.State.Device));

    private Fin<EffectChain> On(EffectChain stack, Option<Option<DisplayDevice>> device)
        => this switch {
            Stack saved => Readable.Bind(_ => device.Exists(host => saved.Effects.Effects.OfType<Effect<ImageFormation>>()
                    .Any(formation => host != formation.State.Device))
                ? EffectChain.Validated(saved.Effects.Effects.Map(effect => Prepared(effect, device)), saved.Effects.Unread)
                : saved.Effects),
            Single { Effect: var effect } => stack.Applied(
                stack.Effects.Find(held => held.Kind == effect.Kind).Match<EffectEdit>(
                    Some: held => new EffectEdit.Replace(Prepared(effect.Replacing(held), device)),
                    None: () => new EffectEdit.Insert(Prepared(effect, device)))),
        };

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
        => from included in looks.Filter(static look => !look.Place.Writable || StandardLooks.All.Exists(stock => stock.Id == look.Id)).Traverse(static look =>
               Fault.Unless(StandardLooks.All.Exists(stock => stock == look), DarkroomReason.Included, look.Id)).As()
           from named in looks.Filter(static look => look.Place.Writable).Traverse(static look =>
               Fault.Unless(!string.IsNullOrWhiteSpace(look.Name), RhinoReason.Unqualified, look.Name)).As()
           from studio in Fault.Unless(hasStudioFolder || !looks.Exists(static look => look.Place == LookPlace.Studio), DarkroomReason.NoStudioFolder, LookPlace.Studio)
           from unique in toSeq(looks.CountBy(static look => look.Id)).Find(static count => count.Value > 1)
               .Traverse(static count => Fin.Fail<Unit>(Fault.Of(DarkroomReason.Duplicate, count.Key))).As()
           from names in NamedLooks(looks)
           select new LookLibrary(looks.Strict(), hasStudioFolder);

    private static Fin<Unit> NamedLooks(Seq<Look> looks)
        => toSeq(looks.Filter(static look => look.Place.Writable).CountBy(static look => (look.Place, look.Name)))
            .Find(static count => count.Value > 1)
            .Match<Fin<Unit>>(Some: static count => Fault.Of(DarkroomReason.Duplicate, count.Key), None: static () => unit);

    public Fin<LookLibrary> Applied(params Seq<LookEdit> edits)
        => edits.FoldM(Looks, static (looks, edit) => edit switch {
            LookEdit.Saved { Look: var look } =>
                from allowed in Fault.Unless(look.Place.Writable && !StandardLooks.All.Exists(stock => stock.Id == look.Id), DarkroomReason.Included, look.Id)
                select looks.Filter(held => held.Id != look.Id).Add(look with { Name = look.Name.Trim() }),
            LookEdit.Updated { Look: var id, Effects: var effects } => Edited(looks, id, held => held is Look.Stack target
                ? Some<Look>(target with { Effects = effects })
                : Fault.Of(DarkroomReason.MissingLook, id), DarkroomReason.MissingLook),
            LookEdit.Renamed { Look: var id, Name: var name } => Edited(looks, id, held => Some(held with { Name = name.Trim() })),
            LookEdit.Moved { Look: var id, Place: var place } => Edited(looks, id, held => Some(held with { Place = place })),
            LookEdit.Deleted { Look: var id } => Edited(looks, id, static _ => Option<Look>.None),
        }).As().Bind(looks => Validated(looks, HasStudioFolder));

    private static Fin<Seq<Look>> Edited(Seq<Look> looks, Guid id, Func<Look, Fin<Option<Look>>> change, DarkroomReason? missing = null)
        => from found in looks.Find(look => look.Id == id).ToFin(Fault.Of(missing ?? DarkroomReason.Missing, id))
           from allowed in Fault.Unless(found.Place.Writable, DarkroomReason.Included, id)
           from replaced in change(found)
           select looks.Choose(look => look.Id == id ? replaced : Some(look));

    // --- [STORAGE]

    private const int FileSchemaVersion = 1;

    private static readonly DictionaryCodec<Seq<StoredLook>> s_document =
        DictionaryCodec.Of(nameof(Looks), FileSchemaVersion, StoreCodec.Json<Seq<StoredLook>>(EffectCatalog.Standard.Info.Options));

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

    private static readonly Atom<(uint Document, long Revision)> s_edited = Atom((Document: 0u, Revision: 0L));
    private static readonly Atom<long> s_fileChanges = Atom(0L);
    private static readonly Channel<Unit> s_gate = Channel.CreateBounded<Unit>(1);
    private static readonly Atom<HashMap<PresetTier.Stored, Seq<FileLook>>> s_seen = Atom(HashMap<PresetTier.Stored, Seq<FileLook>>());
    private static readonly Ref<HashMap<PresetTier.Stored, Owned<TierWatch>>> s_watch =
        Ref(HashMap<PresetTier.Stored, Owned<TierWatch>>());
    private static readonly Ref<Claims> s_writing = Ref(new Claims([], []));
    private static readonly Atom<HashMap<(uint Document, Guid Look), PendingMove>> s_moving = Atom(HashMap<(uint Document, Guid Look), PendingMove>());

    private sealed record TierWatch(LiveSnapshot<StoredLook> Snapshot, Atom<bool> Active);

    private sealed record FileLook(string Key, Revision Revision, Look Look);
    private sealed record TierLooks(LookPlace Place, PresetTier.Stored Tier, Seq<FileLook> Files);
    private sealed record LookChange(Guid Id, Option<Look> Before, Option<Look> After) {
        public LookChange In(LookPlace place)
            => this with { Before = Before.Filter(look => look.Place == place), After = After.Filter(look => look.Place == place) };

        public bool Affects(LookPlace place) => Before.Exists(look => look.Place == place) || After.Exists(look => look.Place == place);
    }
    private sealed record PendingMove(PresetTier.Stored Tier, FileLook Source, StoredLook Target);
    private sealed record FileChange(PresetTier.Stored Tier, string Key, Option<FileLook> Before, Option<Look> After);
    private sealed record Claims(HashSet<Guid> Ids, HashSet<(PresetTier.Stored Tier, string Name)> Names) {
        public bool Overlaps(Claims other) => Ids.Overlaps(other.Ids) || Names.Overlaps(other.Names);
        public Claims Add(Claims other) => new(Ids.Union(other.Ids), Names.Union(other.Names));

        public static Claims Of(Seq<(LookPlace Place, PresetTier.Stored Tier)> tiers, Seq<LookChange> changes)
            => new(toHashSet(changes.Map(static change => change.Id)), toHashSet(
                from tier in tiers
                from change in changes
                let placed = change.In(tier.Place)
                from look in placed.Before.ToSeq() + placed.After.ToSeq()
                select (tier.Tier, look.Name)));
    }

    private static IO<Instant> Now => IO.lift(static () => DarkroomPlugIn.Now);

    private static IO<Seq<(LookPlace Place, PresetTier.Stored Tier)>> Tiers
        => from user in IO.lift(static () => Session.PlugIn.Bind(static plugIn => PresetTier.Folder(new SettingsLocation.User(plugIn), nameof(Looks))))
           from settings in DarkroomSettings.Stored.Read
           let studio = settings.Looks.Map(static folder => new PresetTier.Stored(new FolderAddress(folder), nameof(Looks)))
           select studio.Filter(tier => tier != user).Match(
               Some: tier => Seq((LookPlace.Library, user), (LookPlace.Studio, tier)),
               None: () => Seq((LookPlace.Library, user)));

    public static StateSource<LookLibrary> Of(RhinoDoc doc)
        => new(
            Read: Read(doc).Map(static library => Seq(library)),
            Changed: Source.merge(Documents(doc), HostEvent.Of(s_fileChanges).Signal().Feed),
            Write: commit => Written(doc, commit));

    public static IO<LookLibrary> Read(RhinoDoc doc) => Documented(doc).Bind(Collected);

    internal static IO<(LookLibrary Looks, DarkroomSnapshot Grade)> ReadWithGrade(RhinoDoc doc)
        => from current in RenderSettingsSource.Read(doc, static settings => {
            RenderSettingsSource source = new RenderSettingsSource.Detached(settings);
            return from grade in DarkroomSnapshot.Read(source)
                   from documented in Documented(source)
                   select (Grade: grade, Documented: documented);
        })
           from collected in Collected(current.Documented)
           select (Looks: collected, current.Grade);

    private static IO<LookLibrary> Collected(Seq<Look> documented)
        => from tiers in Tiers
           from observed in IO.lift(static () => s_watch.Value)
           from cache in s_seen.ValueIO
           from files in tiers.MapM(row => (observed.Find(row.Tier).Exists(static watch => watch.Value.Active.Value)
                   ? cache.Find(row.Tier) : None)
               .Map(static rows => IO.pure(rows)).IfNone(() => AvailableFiles(
                   Serialized(Filed(row.Place, row.Tier).Bind(rows => Retained(row.Tier, rows, []))), cache, row.Tier)))
           select Collected(tiers, documented, files.Flatten().Map(static row => row.Look));

    private static LookLibrary Collected(Seq<(LookPlace Place, PresetTier.Stored Tier)> tiers, Seq<Look> documented, Seq<Look> filed)
        => new(toSeq((StandardLooks.All + documented + filed).DistinctBy(static look => look.Id)).Strict(),
            tiers.Exists(static row => row.Place == LookPlace.Studio));

    public static StateSource<Option<Guid>> ActiveLook(RhinoDoc doc)
        => new(
            Read: RenderSettingsSource.Dictionary(doc).Load(DarkroomSnapshot.Active).Map(static value => Seq(value.IfNone(Option<Guid>.None))),
            Changed: Documents(doc),
            Write: commit => DarkroomSnapshot.Of(doc, Some<Redraw>(new Redraw.Silent())).Write(new Commit<DarkroomSnapshot>(commit.Name,
                snapshot => commit.Change(snapshot.ActiveLook).Map(active => snapshot with { ActiveLook = active }))) >> Changed(doc.RuntimeSerialNumber));

    public static IO<Unit> Apply(RhinoDoc doc, Look look, string commitName)
        => from opened in OpenDocument(doc)
           from prepared in look switch {
               Look.Stack stack => Available(doc, stack),
               Look.Single => Ready(doc, look).Map(_ => (Look: look, Findings: Seq<string>())),
           }
           from written in (
               OpenDocument(doc) >> DarkroomSnapshot.Of(doc).Write(new Commit<DarkroomSnapshot>(commitName, before => prepared.Look.On(before.Stack)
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
        => !needed.Owners.Exists(id => absent.Owners.Exists(other => other == id))
            && !needed.Images.Exists(path => absent.Images.Exists(other => string.Equals(other, path, StringComparison.Ordinal)))
            && !needed.Luts.Exists(path => absent.Luts.Exists(other => string.Equals(other, path, StringComparison.Ordinal)));

    private static IO<Seq<string>> Missing(Seq<string> paths, Func<string, IO<Unit>> read)
        => toSeq(paths.Distinct(StringComparer.Ordinal)).MapM(path => read(path).Map(static _ => Option<string>.None)
                | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), _ => IO.pure(Some(path))))
            .Map(static rows => rows.Somes().Strict());

    public static IO<Unit> Apply(RhinoDoc doc, Look.Single look, Guid target, string commitName)
        => OpenDocument(doc) >> Ready(doc, look)
            >> (OpenDocument(doc) >> StackEffect.Of<DarkroomEffect>(doc).Write(new Commit<EffectChain>(commitName, stack =>
                from held in stack.Find(target).ToFin(Fault.Of(DarkroomReason.Missing, target))
                from same in Fault.Unless(look.Effect.Kind == held.Kind, ImagingReason.Mismatch, held.Kind.Name)
                let replacing = Look.Prepared(look.Effect.Replacing(held), held is Effect<ImageFormation> formation ? Some(formation.State.Device) : None)
                from updated in stack.Applied(new EffectEdit.Replace(replacing))
                select updated))).OnMainThread;

    public static IO<Unit> Edit(RhinoDoc doc, LookEdit edit, string commitName)
        => Written(doc, new(commitName, library => library.Applied(edit)), edit switch {
            LookEdit.Saved { Look: Look.Stack stack } => Some(stack.Id),
            LookEdit.Updated { Look: var id } => Some(id),
            LookEdit.Saved { Look: Look.Single } or LookEdit.Renamed or LookEdit.Moved or LookEdit.Deleted => None,
        });

    private static Source<Unit> Documents(RhinoDoc doc) => Documents(doc, doc.RuntimeSerialNumber);

    private static Source<Unit> Documents(RhinoDoc doc, uint serial)
        => (EffectList.Changed(doc) + HostEvent.Of(s_edited).Choose(change => Conversions.Present(change.Document == serial, unit))).Feed;

    private static IO<Unit> Changed(uint serial) => s_edited.SwapIO(held => (serial, held.Revision + 1)).Map(unit);

    private static IO<Seq<Look>> Documented(RenderSettingsSource source)
        => RenderSettingsSource.Dictionary(source).Load(s_document)
            .Bind(static stored => IO.lift(stored.IfNone([]).Traverse(static row => row.Placed(LookPlace.Document)).As()));

    private static IO<Seq<FileLook>> Filed(LookPlace place, PresetTier.Stored tier)
        => IO.lift(() => s_watch.Value.Find(tier).Filter(static watch => watch.Value.Active.Value))
            .Bind(watched => watched.Match(
                Some: held => held.Value.Snapshot.Refresh().Map(static snap => snap.Entries)
                    | @catch(static error => error.Is(Errors.Closed), _ => ReadEntries(tier)),
                None: () => ReadEntries(tier)))
            .Bind(entries => Accepted(place, entries));

    private static IO<Seq<DocumentEntry<StoredLook>>> ReadEntries(PresetTier.Stored tier)
        => tier.Address.Use(Now, store => store.Run(Document.ListValues(tier.Collection, s_file, maxSchemaVersion: Some(FileSchemaVersion))));

    private static IO<Seq<FileLook>> Accepted(LookPlace place, Seq<DocumentEntry<StoredLook>> entries) {
        (Seq<FileLook> looks, Seq<Error> errors) = entries.Fold((Looks: Seq<FileLook>(), Errors: Seq<Error>()), (state, entry) => entry switch {
            DocumentEntry<StoredLook>.Decoded { Stored: var stored } => stored.Value.Placed(place).Match(
                Succ: look => (state.Looks.Add(new FileLook(stored.Key, stored.Revision, look)), state.Errors),
                Fail: error => (state.Looks, state.Errors.Add(error))),
            DocumentEntry<StoredLook>.Corrupt { Error: var error } => (state.Looks, state.Errors.Add(error)),
            DocumentEntry<StoredLook>.Newer or DocumentEntry<StoredLook>.Older or DocumentEntry<StoredLook>.Missing => state,
        });
        return errors.IterM(SessionFailure).Map(_ => looks);
    }

    // --- [EDITS]

    private static IO<Unit> Written(RhinoDoc doc, Commit<LookLibrary> commit, Option<Guid> kept = default)
        => (from serial in OpenDocument(doc)
            from tiers in Tiers
            from documented in Documented(doc)
            from rows in Serialized(Listed(tiers, tolerateUnavailable: true))
            let current = Collected(tiers, documented, rows.Bind(static row => row.Files.Map(static file => file.Look)))
            from next in IO.lift(commit.Change(current).Bind(held => Validated(held.Looks, current.HasStudioFolder)))
            let changes = (current.Looks.Map(static look => look.Id) + next.Looks.Map(static look => look.Id)).Distinct()
                .Map(id => new LookChange(id, current.Find(id), next.Find(id))).Filter(static change => change.Before != change.After).Strict()
            let candidate = kept.Bind(next.FindStack)
            from written in when(!changes.IsEmpty || candidate.IsSome, WriteChanges(doc, serial, commit.Name, candidate, tiers, rows, changes)).As()
            select unit).Bracket();

    private static IO<uint> OpenDocument(RhinoDoc doc)
        => IO.lift(() => Conversions.Present(!doc.IsClosing && RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber) is not null, doc.RuntimeSerialNumber)
            .ToFin(Fault.Of(RhinoReason.Unavailable, doc.RuntimeSerialNumber))).OnMainThread;

    private static IO<Seq<TierLooks>> Listed(Seq<(LookPlace Place, PresetTier.Stored Tier)> tiers, bool tolerateUnavailable = false)
        => s_seen.ValueIO.Bind(cache => tiers.MapM(row =>
            (tolerateUnavailable ? AvailableFiles(Filed(row.Place, row.Tier), cache, row.Tier) : Filed(row.Place, row.Tier))
                .Map(files => new TierLooks(row.Place, row.Tier, files))));

    private static IO<Seq<FileLook>> AvailableFiles(IO<Seq<FileLook>> load, HashMap<PresetTier.Stored, Seq<FileLook>> cache, PresetTier.Stored tier)
        => load | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), error => SessionFailure(error).Map(_ => cache.Find(tier).IfNone([])));

    private static IO<Unit> WriteChanges(RhinoDoc doc, uint serial, string name, Option<Look.Stack> kept,
        Seq<(LookPlace Place, PresetTier.Stored Tier)> tiers, Seq<TierLooks> baseline, Seq<LookChange> changes)
        => (from pending in s_moving.ValueIO
            let returning = changes.Choose(change => change.In(LookPlace.Document).Before
                .Bind(_ => change.After.Filter(static look => look.Place != LookPlace.Document))
                .Bind(target => pending.Find((serial, change.Id))
                    .Filter(move => tiers.Find(row => row.Place == target.Place).Exists(row => row.Tier != move.Tier)))).Strict()
            let destinations = tiers.Filter(row => changes.Exists(change => change.Affects(row.Place))).Strict()
            let affected = toSeq((destinations + returning.Map(static move => (move.Source.Look.Place, move.Tier)))
                .DistinctBy(static row => row.Tier)).Strict()
            let names = Claims.Of(destinations, changes)
            from claimed in Claim(names.Add(new Claims([], toHashSet(returning.Map(static move => (move.Tier, move.Source.Look.Name))))))
            from written in Serialized(
                    from latest in Listed(affected)
                    from planned in IO.lift(FilesToChange(baseline, latest.Filter(row => destinations.Exists(target => target.Tier == row.Tier)), serial, pending, changes))
                    from retired in IO.lift(returning.Traverse(move => Retired(latest, move)).As())
                    from applied in Publish(planned + retired.Somes())
                    select applied)
                .Bind(staged => WriteDocument(doc, serial, name, kept, changes, baseline)
                    | @catch(error => Serialized(Revert(staged, error)).Bind(IO.fail<bool>)))
                .Ensuring(when(!affected.IsEmpty, Refreshed(affected, claimed.Ids, signal: true)).As())
            from changed in Changed(serial)
            from echoed in when(written, IO.lift(() => RhinoApp.WriteLine(name)).OnMainThread).As()
            select unit).Uninterrupted;

    private static IO<Claims> Claim(Claims wanted)
        => Scopes.Acquired(
            s_writing.Exchange(held => held.Overlaps(wanted) ? held : held.Add(wanted))
                .Bind(prior => IO.lift(Fault.Unless(!prior.Overlaps(wanted), DataReason.Contended, wanted))).Map(_ => wanted),
            static claimed => s_writing.Exchange(held => new Claims(held.Ids.Except(claimed.Ids), held.Names.Except(claimed.Names))).Map(unit));

    private static Fin<Seq<FileChange>> FilesToChange(Seq<TierLooks> baseline, Seq<TierLooks> latest,
        uint serial, HashMap<(uint Document, Guid Look), PendingMove> pending, Seq<LookChange> changes)
        => latest.Traverse(row => {
            Seq<FileLook> original = baseline.Find(tier => tier.Tier == row.Tier).Map(static tier => tier.Files).IfNone([]);
            return changes.Filter(change => change.Affects(row.Place)).Traverse(change =>
                    from same in Fault.Unless(Version(row.Files, change.Id) ==
                            Version(original, change.Id),
                        DataReason.Conflict, change.Id)
                    let target = change.In(row.Place)
                    let held = row.Files.Filter(file => file.Look.Id == change.Id).Strict()
                    from unique in Fault.Unless(held.Count <= 1, DarkroomReason.Duplicate, change.Id)
                    let before = held.Head
                    from permitted in Fault.Unless(before.IsNone || target.Before.IsSome ||
                            pending.Find((serial, change.Id)).Exists(move => move.Tier == row.Tier && Some(move.Source.Revision) == before.Map(static file => file.Revision)),
                        DataReason.Conflict, change.Id)
                    from named in target.After.Traverse(look => Fault.Unless(!row.Files.Exists(file => file.Look.Id != look.Id
                            && string.Equals(file.Look.Name, look.Name, StringComparison.Ordinal)
                            && !changes.Exists(change => change.Id == file.Look.Id && change.In(row.Place).After
                                .ForAll(other => !string.Equals(other.Name, look.Name, StringComparison.Ordinal)))),
                        DarkroomReason.Duplicate, (look.Place, look.Name))).As()
                    select Conversions.Present(target.After.IsSome || (before.IsSome && change.In(LookPlace.Document).After.IsNone),
                        new FileChange(row.Tier, before.Map(static file => file.Key).IfNone(() => change.Id.ToString("N", CultureInfo.InvariantCulture)), before, target.After))).As()
                .Map(static eligible => eligible.Somes());
        })
            .As().Map(static rows => toSeq(rows.Flatten().OrderBy(static change => change.After.IsNone)).Strict());

    private static Seq<(string Key, Revision Revision)> Version(Seq<FileLook> files, Guid id)
        => files.Filter(file => file.Look.Id == id).Map(static row => (row.Key, row.Revision)).Strict();

    private static Fin<Option<FileChange>> Retired(Seq<TierLooks> latest, PendingMove move)
        => latest.Find(row => row.Tier == move.Tier).Map(row => row.Files.Filter(file => file.Look.Id == move.Source.Look.Id).Strict())
            .IfNone([]) switch {
                [] => Option<FileChange>.None,
                [var row] when row.Revision == move.Source.Revision && string.Equals(row.Key, move.Source.Key, StringComparison.Ordinal) =>
                    Some(new FileChange(move.Tier, move.Source.Key, Some(row), None)),
                _ => Fault.Of(DataReason.Conflict, move.Source.Look.Id),
            };

    private static IO<Seq<IO<Unit>>> Publish(Seq<FileChange> changes)
        => changes.FoldM(Seq<IO<Unit>>(), static (undo, change) => ApplyFile(change)
            .Map(reverse => reverse.Cons(undo))
            | @catch(error => Revert(undo, error).Bind(IO.fail<Seq<IO<Unit>>>))).As();

    private static IO<Error> Revert(Seq<IO<Unit>> undo, Error cause)
        => Calls.Each(undo).Map(_ => cause).IfFail(failure => IO.pure(Error.Many(Seq(cause, failure))));

    private static IO<IO<Unit>> ApplyFile(FileChange change)
        => change.After.Match(
            Some: look => Put(change.Tier, change.Key, look,
                    change.Before.Map<Precondition>(static row => new Precondition.Matching(row.Revision)).IfNone(static () => new Precondition.Absent()))
                .Map(written => change.Before.Match(
                    Some: held => Put(change.Tier, change.Key, held.Look, new Precondition.Matching(written)).Map(unit),
                    None: () => Delete(change.Tier, change.Key, written))),
            None: () => IO.lift(change.Before.ToFin(Fault.Of(DarkroomReason.Missing, change.Key)))
                .Map(held => (Held: held, Undo: Put(change.Tier, change.Key, held.Look, new Precondition.Absent()).Map(unit)))
                .Bind(row => Delete(change.Tier, change.Key, row.Held.Revision).Map(_ => row.Undo)));

    private static IO<Revision> Put(PresetTier.Stored tier, string key, Look look, Precondition condition)
        => IO.lift(StoredLook.From(look)).Bind(stored => tier.Address.Use(Now,
            store => store.Run(Document.Put(tier.Collection, key, stored, s_file, Some(condition), schemaVersion: Some(FileSchemaVersion)))));

    private static IO<Unit> Delete(PresetTier.Stored tier, string key, Revision revision)
        => tier.Address.Use(Now, store => store.Run(Document.Delete(tier.Collection, key, Some<Precondition>(new Precondition.Matching(revision)))))
            .Bind(removed => IO.lift(Fault.Unless(removed, DataReason.NotFound, key)));

    private static IO<bool> WriteDocument(RhinoDoc doc, uint serial, string name, Option<Look.Stack> kept, Seq<LookChange> changes, Seq<TierLooks> files)
        => (from open in OpenDocument(doc)
            let local = changes.Filter(static change => change.Affects(LookPlace.Document)).Strict()
            from moved in IO.lift(local.Traverse(change => MoveToDocument(change, files)).As())
            from save in local.IsEmpty ? Selection(doc, kept).Map(static selected => selected.IsSome) : IO.pure(value: true)
            from committed in save
                ? Commits.Commit(doc, name, RenderSettingsSource.Edit(doc, Step.Write<RenderSettings>(settings => {
                    RenderSettingsSource source = new RenderSettingsSource.Detached(settings);
                    DictionaryOwner dictionary = RenderSettingsSource.Dictionary(source);
                    return from planned in Conversions.Present(!local.IsEmpty, source).Traverse(current =>
                               Documented(current).Bind(prior => IO.lift(UpdatedDocument(prior, local.Map(static change => change.In(LookPlace.Document)))))).As()
                           from selected in Selection(source, kept)
                           from stored in planned.Traverse(rows => dictionary.Save(s_document, rows)).As()
                           from active in selected.Traverse(id => dictionary.Save(DarkroomSnapshot.Active, Some(id))).As()
                           select unit;
                })), redraw: Some<Redraw>(new Redraw.Silent()))
                    .Map(static receipt => receipt.Recording is Recording.Own)
                : IO.pure(!changes.IsEmpty)
            from tracked in when(!local.IsEmpty, s_moving.SwapIO(held => local.Zip(moved).Fold(held, (moves, pair) =>
                Tracked(moves, serial, pair.First, pair.Second))).Map(unit)).As()
            select committed).OnMainThread;

    private static IO<Option<Guid>> Selection(RenderSettingsSource source, Option<Look.Stack> kept)
        => kept.Traverse(look => DarkroomSnapshot.Read(source)
            .Map(snapshot => Conversions.Present(snapshot.ActiveLook != Some(look.Id) && look.Matches(snapshot.Stack), look.Id))).As()
            .Map(static selected => selected.Flatten());

    private static Fin<Seq<StoredLook>> UpdatedDocument(Seq<Look> current, Seq<LookChange> changes)
        => from applicable in changes.Traverse(change => Fault.Unless(
               Equivalent(current.Find(look => look.Id == change.Id), change.Before), DataReason.Conflict, change.Id)).As()
           let byId = toHashMap(changes.Map(static change => (change.Id, change)))
           let next = current.Choose(look => byId.Find(look.Id).Match(Some: static change => change.After, None: () => Some(look)))
               + changes.Filter(static change => change.Before.IsNone).Choose(static change => change.After)
           from named in NamedLooks(next)
           from encoded in next.Traverse(StoredLook.From).As()
           select encoded;

    private static bool Equivalent(Option<Look> left, Option<Look> right)
        => left == right || left.Exists(first => right.Exists(second => StoredLook.From(first).ToOption()
            .Exists(held => StoredLook.From(second).ToOption().Exists(held.Matches))));

    private static Fin<Option<PendingMove>> MoveToDocument(LookChange change, Seq<TierLooks> files)
        => (from target in change.In(LookPlace.Document).After
            from original in change.Before.Filter(static look => look.Place != LookPlace.Document)
            from tier in files.Find(row => row.Place == original.Place)
            from source in tier.Files.Find(row => row.Look.Id == original.Id)
            select (tier.Tier, Source: source, Target: target))
            .Traverse(row => StoredLook.From(row.Target).Map(stored => new PendingMove(row.Tier, row.Source, stored))).As();

    private static HashMap<(uint Document, Guid Look), PendingMove> Tracked(HashMap<(uint Document, Guid Look), PendingMove> moves,
        uint serial, LookChange change, Option<PendingMove> added)
        => (added || change.In(LookPlace.Document).After.Bind(look => moves.Find((serial, change.Id))
                .Bind(move => StoredLook.From(look).ToOption().Map(target => move with { Target = target }))))
            .Match(Some: move => moves.AddOrUpdate((serial, change.Id), move), None: () => moves.Remove((serial, change.Id)));

    // --- [DOCUMENT PUBLICATION]

    private closed record Publication(uint Serial) {
        internal sealed record Saved(uint Serial, FilePath Path, Seq<PendingMove> Moves) : Publication(Serial);
        internal sealed record Closed(uint Serial) : Publication(Serial);
    }

    internal static IO<Unit> Follow
        => from channel in Scopes.Acquired(IO.lift(static () => Channel.CreateUnbounded<Publication>()),
               static saves => IO.lift(() => ignore(saves.Writer.TryComplete())))
           from saved in DocumentEvents.Saved.Choose(static save => save is {
               Automatic: false, Selected: false, State: var state, Destination: SaveDestination.Document document,
           } && state == Some(WriteState.Succeeded) ? Some((save.Document, document.Path)) : None)
               .Subscribe(save => Some(s_moving.Value.Filter((key, _) => key.Document == save.Document).Values.ToSeq().Strict())
                   .Filter(static moves => !moves.IsEmpty).Iter(moves => ignore(channel.Writer.TryWrite(new Publication.Saved(save.Document, save.Path, moves)))))
           from closed in DocumentEvents.Closing.WithHeadless().Marks().Subscribe(serial => ignore(channel.Writer.TryWrite(new Publication.Closed(serial))))
           from released in Scopes.Released(Calls.Each(Seq(
               s_moving.SwapIO(static _ => HashMap<(uint, Guid), PendingMove>()).Map(unit),
               s_seen.SwapIO(static _ => HashMap<PresetTier.Stored, Seq<FileLook>>()).Map(unit))).Map(unit))
           from watches in Scopes.Released(IO.lift(static () => toSeq(s_watch.Value.Keys))
               .Bind(static tiers => Calls.Each(tiers.Map(static tier => Scopes.Clear(s_watch, tier))).Map(unit)))
           from folders in IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1)))
           from settings in DarkroomSettings.Stored.Changed(_ => folders.Post(unit))
           from watching in Scopes.Forked(folders.Source.ReduceIO(unit, static (_, _) => WatchFolders.Map(static _ => Reduced.Continue(unit))))
           from needed in folders.Post(unit)
           from worker in Scopes.Forked(new Source<Publication>(SourceT.lift<IO, Publication>(channel))
               .ReduceIO(unit, (_, notice) => (Published(notice) | @catch(static error => !error.IsCancellation, SessionFailure))
                   .Map(static _ => Reduced.Continue(unit))))
           select unit;

    private static IO<Unit> Published(Publication notice)
        => notice switch {
            Publication.Closed { Serial: var serial } => s_moving.SwapIO(held => held.Filter((key, _) => key.Document != serial)).Map(unit),
            Publication.Saved save =>
                from persisted in new ArchiveHeader(save.Path).Settings(settings => use(IO.lift(() => settings.RenderSettings))
                    .Bind(render => RenderSettingsSource.Dictionary(new RenderSettingsSource.Detached(render)).Load(s_document)).Bracket())
                from completed in Calls.Each(save.Moves.Filter(move => persisted.Exists(looks => looks.Exists(move.Target.Matches)))
                    .Map(move => FinishMove(save.Serial, move)))
                select unit,
        };

    private static IO<Unit> FinishMove(uint serial, PendingMove move)
        => (from claimed in Claim(new Claims([move.Target.Id], [(move.Tier, move.Source.Look.Name)]))
            let key = (serial, move.Target.Id)
            from pending in s_moving.ValueIO.Map(moves => moves.Find(key) == Some(move))
            from retired in when(pending,
                from completed in Serialized(Delete(move.Tier, move.Source.Key, move.Source.Revision)
                    | @catch(static error => DataReason.NotFound.IsCauseOf(error), static _ => unitIO)
                    | @catch(static error => DataReason.Conflict.IsCauseOf(error), SessionFailure))
                from refreshed in Refreshed(Seq((move.Source.Look.Place, move.Tier)), claimed.Ids, signal: true)
                from removed in s_moving.SwapIO(held => held.Remove(key))
                select unit).As()
            select unit).Bracket();

    private static IO<Unit> SessionFailure(Error error) => IO.lift(() => Session.Failed(error));

    // --- [OBSERVATION]

    private static IO<Unit> FolderChanged => s_fileChanges.SwapIO(static revision => revision + 1).Map(unit);

    private static IO<Unit> WatchFolders
        => from tiers in Tiers
           let current = s_watch.Value
           let wanted = toHashSet(tiers.Map(static row => row.Tier))
           let retired = toSeq(current.Keys).Filter(tier => !wanted.Contains(tier))
           let starting = tiers.Filter(row => !current.Find(row.Tier).Exists(static watch => watch.Value.Active.Value))
           from changed in when(!retired.IsEmpty || !starting.IsEmpty, Calls.Each(retired.Map(static tier => Scopes.Clear(s_watch, tier))
               + starting.Map(static row => Scopes.Replace(s_watch, row.Tier, WatchingTier(row.Place, row.Tier)).Map(unit)
                   | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), SessionFailure))).Map(unit)
               >> Serialized(s_seen.SwapIO(cache => cache.Filter((tier, _) => wanted.Contains(tier)))).Map(unit) >> FolderChanged).As()
           select unit;

    private static IO<TierWatch> WatchingTier(LookPlace place, PresetTier.Stored tier)
        => (from store in Scopes.Acquired(tier.Address.Open(Now), static store => IO.liftVAsync(() => store.DisposeAsync().ToUnit()))
            from snapshot in Scopes.Acquired(ChangeNotice.Snapshot(store, tier.Collection, s_file, maxSchemaVersion: Some(FileSchemaVersion)),
                static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()))
            from active in atomIO(value: true)
            from watched in Scopes.Forked(snapshot.Changed.ReduceIO(unit, (_, next) => (next.State switch {
                    LiveState.Live => Serialized(Reconciled(tier, Accepted(place, next.Entries), []))
                        .Bind(notices => when(!notices.IsEmpty, MainLoop.Post(
                            IO.lift(() => WriteNotices(LocalText.Culture, place, notices)) >> FolderChanged)).As())
                        | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), SessionFailure),
                    LiveState.Reconnecting { Cause: var cause } or LiveState.Failed { Cause: var cause } => SessionFailure(cause),
                    LiveState.Disposed => unitIO,
                }).Map(static _ => Reduced.Continue(unit)))
                .Ensuring(active.SwapIO(static _ => false).Map(unit)))
            from started in Serialized(snapshot.Read.Bind(initial => Accepted(place, initial.Entries)).Bind(files => Retained(tier, files, [])))
            select new TierWatch(snapshot, active)).BracketFail();

    private static IO<Unit> Refreshed(Seq<(LookPlace Place, PresetTier.Stored Tier)> tiers, HashSet<Guid> settled, bool signal = false)
        => Serialized(tiers.MapM(tier => Reconciled(tier.Tier, Filed(tier.Place, tier.Tier), settled)
                .Map(notices => (tier.Place, Notices: notices))))
            .Bind(rows => when(signal || rows.Exists(static row => !row.Notices.IsEmpty), MainLoop.Post(
                IO.lift(() => rows.Iter(row => WriteNotices(LocalText.Culture, row.Place, row.Notices))) >> FolderChanged)).As())
            | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled),
                error => SessionFailure(error) >> when(signal, MainLoop.Post(FolderChanged)).As());

    private static IO<Seq<(string Message, string Name)>> Reconciled(PresetTier.Stored tier, IO<Seq<FileLook>> read, HashSet<Guid> settled)
        => from before in s_seen.ValueIO.Map(cache => cache.Find(tier))
           from current in read
           from after in Retained(tier, current, settled)
           select before.Map(prior => Notices(
               prior.Filter(row => !settled.Contains(row.Look.Id)), after.Filter(row => !settled.Contains(row.Look.Id)))).IfNone([]);

    private static IO<Seq<FileLook>> Retained(PresetTier.Stored tier, Seq<FileLook> current, HashSet<Guid> settled)
        => from writing in IO.lift(() => s_writing.Value.Ids.Except(settled))
           from tracked in s_seen.SwapIO(held => held.AddOrUpdate(tier, writing.IsEmpty ? current :
               toSeq((current.Filter(row => !writing.Contains(row.Look.Id))
                   + held.Find(tier).IfNone([]).Filter(row => writing.Contains(row.Look.Id))).OrderBy(static row => row.Key, StringComparer.Ordinal)).Strict()))
           select tracked.Find(tier).IfNone([]);

    private static Seq<(string Message, string Name)> Notices(Seq<FileLook> prior, Seq<FileLook> current) {
        HashMap<Guid, FileLook> before = toHashMap(prior.Map(static row => (row.Look.Id, row)));
        HashSet<Guid> after = toHashSet(current.Map(static row => row.Look.Id));
        return (prior.Filter(row => !after.Contains(row.Look.Id)).Map(static row => ("Notice.Look.ExternalRem", row.Look.Name))
            + current.Choose(row => before.Find(row.Look.Id).Match(
                Some: old => Conversions.Present(!string.Equals(old.Key, row.Key, StringComparison.Ordinal) || old.Revision != row.Revision,
                    (!string.Equals(old.Key, row.Key, StringComparison.Ordinal) || !string.Equals(old.Look.Name, row.Look.Name, StringComparison.Ordinal)
                        ? "Notice.Look.ExternalRen" : "Notice.Look.ExternalUpd", row.Look.Name)),
                None: () => Some(("Notice.Look.ExternalAdd", row.Look.Name))))).Strict();
    }

    private static Unit WriteNotices(CultureInfo culture, LookPlace place, Seq<(string Message, string Name)> notices)
        => notices.Iter(notice => RhinoApp.WriteLine(DarkroomWords.Write(culture, notice.Message, ("name", notice.Name), ("place", DarkroomWords.Place(place, culture)))));

    private static IO<T> Serialized<T>(IO<T> work)
        => IO.liftVAsync(static scope => s_gate.Writer.WriteAsync(unit, scope.Token).ToUnit())
            .Using(_ => work, static permit => IO.lift(static () => ignore(s_gate.Reader.TryRead(out _))));

    // --- [WIRE_FORMAT]

    private sealed record StoredLook(Guid Id, string Name, bool Single, EffectChain Effects) {
        public bool Matches(StoredLook other)
            => Id == other.Id && Single == other.Single && string.Equals(Name, other.Name, StringComparison.Ordinal)
                && Look.SameGrade(Effects, other.Effects);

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
