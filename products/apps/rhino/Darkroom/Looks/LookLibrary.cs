using System.Globalization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;

namespace Darkroom.Looks;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LookPlace {
    public static readonly LookPlace Included = new(nameof(Included));
    public static readonly LookPlace Document = new(nameof(Document));
    public static readonly LookPlace Library = new(nameof(Library));
}

internal closed record Look(Guid Id, string Name, LookPlace Place) {
    internal sealed record Stack(Guid Id, string Name, LookPlace Place, EffectChain Effects) : Look(Id, Name, Place);
    internal sealed record Single(Guid Id, string Name, LookPlace Place, Effect Effect) : Look(Id, Name, Place);

    public Fin<EffectChain> On(EffectChain stack)
        => this switch {
            Stack { Effects: var effects } => EffectChain.Validated(effects.Effects.Map(effect => Matching(stack, effect).Map(held => Kept(effect, held)).IfNone(effect)), effects.Unread),
            Single { Effect: var effect } => Matching(stack, effect).Match(
                Some: held => stack.Applied(new EffectEdit.Replace(Kept(effect, held).Replacing(held))),
                None: () => stack.Applied(new EffectEdit.Insert(effect, stack.Effects.TakeWhile(held => held.Kind.Stage <= effect.Kind.Stage).Count))),
        };

    private static Option<Effect> Matching(EffectChain stack, Effect effect) => stack.Effects.Find(held => held.Kind.StateType == effect.Kind.StateType);

    private static Effect Kept(Effect effect, Effect held)
        => (effect, held) switch {
            (Effect<ImageFormation> formed, Effect<ImageFormation> { State.Device: var device }) => formed with { State = formed.State with { Device = device } },
            _ => effect,
        };
}

internal closed record LookEdit {
    internal sealed record Saved(Look Look) : LookEdit;
    internal sealed record Renamed(Guid Look, string Name) : LookEdit;
    internal sealed record Moved(Guid Look, LookPlace Place) : LookEdit;
    internal sealed record Deleted(Guid Look) : LookEdit;
}

internal sealed record LookLibrary {
    private LookLibrary(Seq<Look> looks) => Looks = looks;

    public Seq<Look> Looks { get; }

    // --- [CODECS]

    private static readonly DictionaryCodec<Seq<StoredLook>> s_document =
        DictionaryCodec.Of<Seq<StoredLook>>(nameof(Looks), 1, (JsonTypeInfo<Seq<StoredLook>>)EffectCatalog.Standard.Info.Options.GetTypeInfo(typeof(Seq<StoredLook>)));

    private static readonly StoreCodec<StoredLook> s_file = (JsonTypeInfo<StoredLook>)EffectCatalog.Standard.Info.Options.GetTypeInfo(typeof(StoredLook));

    private static IO<Instant> Now => IO.lift(static () => DarkroomPlugIn.Clock.GetCurrentInstant());

    private static IO<PresetTier.Stored> Library
        => DarkroomSettings.Stored.Read.Bind(static settings => settings.Looks.Match(
            Some: static folder => IO.pure(new PresetTier.Stored(new FolderAddress(folder), nameof(Looks))),
            None: static () => IO.lift(static () => Session.PlugIn.Map(static plugIn => PresetTier.Folder(new SettingsLocation.User(plugIn), nameof(Looks))))));

    private static HostEvent<Unit> Noticed
        => new(nameof(LookLibrary), deliver => Library
            .Bind(tier => useAsync(tier.Address.Open(Now)).Bind(store => store.Run(ChangeNotice.Watch(tier.Collection))))
            .Bind(notices => HostEvent.Of(notices).Signal.Subscribe(deliver)));

    // --- [STATE]

    public static StateSource<LookLibrary> Of(RhinoDoc doc)
        => new(
            Read: Read(doc).Map(static library => Seq(library)),
            Changed: (DocumentEvents.PropertiesChanged.In(doc).Signal
                + Noticed
                + new HostEvent<Unit>(nameof(DarkroomSettings), deliver => HostEvent.Of(DarkroomSettings.Stored.State.Changed).Within(_ => IO.lift(fun(() => deliver(unit))).Bind(_ => Noticed.Subscribe(deliver))))).Feed,
            Write: commit =>
                from current in Read(doc)
                from next in IO.lift(commit.Change(current).Bind(changed => Validated(changed.Looks)))
                from documented in when(current.Placed(LookPlace.Document) != next.Placed(LookPlace.Document), Commits.Commit(doc, commit.Name,
                        IO.lift(next.Placed(LookPlace.Document).Traverse(static look => StoredLook.Of(look)).As()).Bind(stored => RenderSettingsSource.Dictionary(doc).Save(s_document, stored)))
                    .Map(static _ => unit)).As()
                from filed in Library.Bind(tier => tier.Address.Use(Now, store => Filed(store, tier.Collection, current, next)))
                select unit);

    private static IO<LookLibrary> Read(RhinoDoc doc)
        => from stored in RenderSettingsSource.Dictionary(doc).Load(s_document)
           from documented in IO.lift(stored.IfNone([]).Traverse(row => row.Placed(LookPlace.Document)).As())
           from filed in Library.Bind(static tier => tier.Address.Use(Now, store => Listed(store, tier.Collection)))
           select new LookLibrary(StandardLooks.All + documented + filed);

    private static IO<Unit> Filed(Rasm.Data.Store store, string collection, LookLibrary current, LookLibrary next)
        => from put in next.Placed(LookPlace.Library).Filter(look => !current.Looks.Exists(held => held == look)).MapM(look => IO.lift(StoredLook.Of(look)).Bind(stored => store.Run(Document.Put(collection, Keyed(look.Id), stored, s_file))))
           from deleted in current.Placed(LookPlace.Library).Filter(look => !next.Placed(LookPlace.Library).Exists(held => held.Id == look.Id))
               .MapM(look => store.Run(Document.Delete(collection, Keyed(look.Id))))
           select unit;

    private static IO<Seq<Look>> Listed(Rasm.Data.Store store, string collection)
        => store.Run(Document.List(collection)).Bind(rows => rows.MapM(row => Loaded(store, collection, row.Key))).Map(static looks => looks.Somes());

    private static IO<Option<Look>> Loaded(Rasm.Data.Store store, string collection, string key)
        => store.Run(Document.Get(collection, key, s_file))
                .Bind(found => IO.lift(found.Bind(static held => held.Value.ToOption()).ToFin(Fault.Of(DarkroomReason.Missing, key)).Bind(static held => held.Placed(LookPlace.Library))))
                .Map(static look => Some(look))
            | @catch(static error => error.IsExpected && !error.IsCancellation, static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<Look>.None));

    // --- [EDITS]

    public static Fin<LookLibrary> Validated(Seq<Look> looks)
        => ((StandardLooks.All.Map(static look => look.Id) + looks.Filter(static look => look.Place == LookPlace.Included).Map(static look => look.Id)).Distinct()
                .Traverse(id => Fault.Unless(looks.Find(look => look.Id == id) == StandardLooks.All.Find(look => look.Id == id), DarkroomReason.Included, id)).As(),
            toSeq(looks.CountBy(static look => (look.Place, look.Name)).Where(static held => held.Value > 1))
                .Traverse(static held => Fin.Fail<Unit>(Fault.Of(DarkroomReason.Duplicate, held.Key))).As())
            .Apply((_, _) => new LookLibrary(looks))
            .As();

    public Fin<LookLibrary> Applied(params Seq<LookEdit> edits)
        => edits.FoldM(Looks, static (looks, edit) => edit switch {
            LookEdit.Saved { Look: var look } => looks.Filter(held => held.Id != look.Id).Add(look),
            LookEdit.Renamed { Look: var id, Name: var name } => Edited(looks, id, held => Some(held with { Name = name })),
            LookEdit.Moved { Look: var id, Place: var place } => Edited(looks, id, held => Some(held with { Place = place })),
            LookEdit.Deleted { Look: var id } => Edited(looks, id, static _ => Option<Look>.None),
        })
            .As()
            .Bind(Validated);

    private static Fin<Seq<Look>> Edited(Seq<Look> looks, Guid id, Func<Look, Option<Look>> change)
        => guard<Error>(looks.Exists(look => look.Id == id), () => Fault.Of(DarkroomReason.Missing, id)).ToFin()
            .Map(_ => looks.Choose(look => Some(look).Filter(held => held.Id != id) || change(look)));

    // --- [READS]

    public Option<Look> Matching(EffectChain stack) => Looks.Find(look => look is Look.Stack && look.On(stack).ToOption() == Some(stack));

    public Seq<Look.Single> Fitting(EffectKind kind)
        => Looks.Choose(look => look switch {
            Look.Single single when single.Effect.Kind.StateType == kind.StateType => Some(single),
            Look.Single or Look.Stack => Option<Look.Single>.None,
        });

    private Seq<Look> Placed(LookPlace place) => Looks.Filter(look => look.Place == place);

    private static string Keyed(Guid id) => id.ToString("N", CultureInfo.InvariantCulture);

    // --- [STORAGE]

    private sealed record StoredLook(Guid Id, string Name, bool Single, EffectChain Effects) {
        public static Fin<StoredLook> Of(Look look)
            => look switch {
                Look.Stack { Effects: var effects } => new StoredLook(look.Id, look.Name, Single: false, effects),
                Look.Single { Effect: var effect } => EffectChain.Validated([effect]).Map(chain => new StoredLook(look.Id, look.Name, Single: true, chain)),
            };

        public Fin<Look> Placed(LookPlace place)
            => Single switch {
                true => Effects.Effects.Head.ToFin(Fault.Of(DarkroomReason.Missing, Id)).Map(Look (effect) => new Look.Single(Id, Name, place, effect)),
                false => new Look.Stack(Id, Name, place, Effects),
            };
    }
}
