using System.Runtime.Versioning;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Objects;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using UUIDNext;

namespace Rasm.Rhino.Display;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Seq<Action<DisplayModeDescription>> Edits { get; init; }
    public Seq<ModeKey> Keys { get; init; }
}

public sealed record DisplayModeSpec(IO<Seq<DisplayModeDefinition>> Modes) {
    public HashMap<string, DisplayModeDefinition> Successors { get; init; }
    public Seq<HostEvent<Unit>> Refreshed { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode) => Uuid.NewNameBased(owner, mode.Name);

    // --- [REGISTRATION]

    public static IO<Unit> Declared(DisplayModeSpec spec) =>
        from loaded in Reconcile(spec)
        from opened in when(!spec.Successors.IsEmpty, Subscriptions.Watched<DocumentOpenEventArgs>(static (watcher, h) => watcher.EndOpenDocument += h).Documents()
            .Attach(args => IO.lift(() => Conversions.Required(args.Document)).Bind(doc =>
                Reassigned(doc, toHashMap(spec.Successors.AsIterable().Map(static pair => (Uuid.NewNameBased(Session.PlugIn.Id, pair.Key), Id(Session.PlugIn.Id, pair.Value)))))))).As()
        from refreshed in spec.Refreshed.TraverseM(signal => signal.Attach(_ => Reconcile(spec).Map(unit))).As()
        select unit;

    // --- [RECONCILIATION]

    private const string Order = "Order";
    private const string DerivedFrom = "DerivedFrom";

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec) =>
        from owner in IO.lift(static () => Session.PlugIn.Id)
        from package in IO.lift(FolderPath.Installed(Session.Assembly))
        from declared in spec.Modes
        let rows = declared.Map(mode => (Id: Id(owner, mode), Mode: mode)).Strict()
        from present in Products.Many(static () => DisplayModeDescription.GetDisplayModes()).Bind(static modes => modes.TraverseM(static mode => use(IO.pure(mode))).As()).Map(static modes => modes.Map(static mode => (mode.Id, mode.EnglishName)).Strict()).Bracket()
        let ids = toHashSet(rows.Map(static row => row.Id))
        let retired = present.Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.EnglishName) && !ids.Contains(mode.Id))
            .Map(mode => (mode.Id, Successor: spec.Successors.Find(mode.EnglishName).Map(successor => Id(owner, successor)))).Strict()
        from bases in Products.Each(rows.Map(static row => row.Mode.Base).Distinct().Map(static id => Keys(id).Map(table => (Id: id, Table: table))))
        let tables = toHashMap(bases)
        from intended in Products.Each(rows.Map(row => Intended(row.Mode, tables[row.Mode.Base], package).Map(planned => (row.Id, row.Mode, planned.Table, planned.Owned))))
        from stale in Products.Each(intended.Map(row => Stale(row.Id, row.Owned, row.Mode.Keys, present.Exists(mode => mode.Id == row.Id), package)
            .Map(changed => (row.Id, row.Table, row.Owned, Changed: changed))))
        let imports = stale.Filter(static row => row.Changed == Some(value: true))
        from moved in (from imported in Products.Each(imports.Map(static row => Imported(row.Id, row.Table)))
                       from recorded in Products.Each(stale.Filter(static row => row.Changed.IsSome).Map(static row => Record(row.Id, toSeq(row.Owned.Keys))))
                       from left in Retired(rows.Map(static row => row.Id), retired)
                       select left).Finally(IO.lift(DisplayModeDescription.SaveDisplayModes))
        from raised in IO.lift(() => Raise(imports.Map(static row => row.Id) + moved))
        select imports.Map(static row => row.Id);

    public static IO<Unit> Update(Seq<Guid> ids, Seq<Action<DisplayModeDescription>> edits, Seq<ModeKey> keys) =>
        from formatted in IO.lift(() => Ini.Merged(keys).Traverse(static key => key.Value.Formatted(None).Map(text => ((key.Section, key.Key), text))).As())
        from patched in Products.Each(ids.Map(id =>
            from table in Keys(id)
            from touched in Touched(id, edits, table)
            from recorded in Recorded(id).Read
            let owned = touched.AddOrUpdateRange(toHashMap(formatted).AsIterable())
            from written in when(!owned.IsEmpty, Imported(id, table.AddOrUpdateRange(owned.AsIterable())).Map(unit)).As()
            from marked in Record(id, recorded.ToSeq().Bind(static text => toSeq(Ini.Table(text).Keys)) + toSeq(owned.Keys))
            select unit))
        from saved in IO.lift(DisplayModeDescription.SaveDisplayModes)
        from raised in IO.lift(() => Raise(ids))
        select unit;

    private static IO<(HashMap<(Option<string> Section, string Key), string> Table, HashMap<(Option<string> Section, string Key), string> Owned)> Intended(
        DisplayModeDefinition mode, HashMap<(Option<string> Section, string Key), string> source, FolderPath package) =>
        from formatted in IO.lift(() => Ini.Merged(
                Seq(new ModeKey(None, "Name", new ModeValue.Text(mode.Name)), new ModeKey(None, Order, new ModeValue.Whole(0)), new ModeKey(None, "AddToMenu", new ModeValue.Flag(Value: true)))
                + Conversions.Present(source.Find((None, Order)).Bind(Ini.Integral).Exists(static order => order < 0), new ModeKey(None, DerivedFrom, new ModeValue.Id(mode.Base))).ToSeq()
                + mode.Keys)
            .Traverse(key => key.Value.Formatted(Some(package)).Map(text => ((key.Section, key.Key), text))).As())
        from touched in Touched(mode.Base, mode.Edits, source)
        let owned = touched.AddOrUpdateRange(toHashMap(formatted).AsIterable())
        select (source.AddOrUpdateRange(owned.AsIterable()), owned.Filter(static (key, _) => !Volatile(key)));

    private static IO<HashMap<(Option<string> Section, string Key), string>> Touched(Guid source, Seq<Action<DisplayModeDescription>> edits, HashMap<(Option<string> Section, string Key), string> before) =>
        edits.IsEmpty
            ? IO.pure(HashMap<(Option<string> Section, string Key), string>())
            : With(source, staged =>
                from edited in IO.lift(() => edits.Iter(edit => edit(staged)))
                from after in Exported(staged)
                select after.Filter((key, text) => !Volatile(key) && key != (None, "Name") && before.Find(key) != Some(text)));

    private static IO<Option<bool>> Stale(Guid id, HashMap<(Option<string> Section, string Key), string> owned, Seq<ModeKey> keys, bool present, FolderPath package) =>
        present
            ? from live in Keys(id)
              from recorded in Recorded(id).Read
              let differs = owned.Exists((key, text) => !live.Find(key).Exists(held => keys.Find(declared => (declared.Section, declared.Key) == key).Match(
                  Some: declared => declared.Value.Holds(held, Some(package)),
                  None: () => string.Equals(held, text, StringComparison.Ordinal))))
              select Conversions.Present(!differs || Unedited(recorded, live), differs)
            : IO.pure(Some(value: true));

    private static Preference<Option<string>> Recorded(Guid id) =>
        Preferences.Setting(new SettingsNode(new SettingsRoot.PlugInNode(Session.PlugIn.Id)).Child(nameof(DisplayModes)), id.ToString("D"), hidden: true);

    private static IO<Unit> Record(Guid id, Seq<(Option<string> Section, string Key)> owned) =>
        Keys(id).Bind(live => Recorded(id).Write(Ini.Rendered(id, toHashMap(owned.Distinct().Filter(static key => !Volatile(key)).Choose(key => live.Find(key).Map(text => (key, text)))))));

    private static bool Unedited(Option<string> recorded, HashMap<(Option<string> Section, string Key), string> live) =>
        recorded.Map(Ini.Table).Exists(held => !held.IsEmpty && held.ForAll((key, text) => live.Find(key) == Some(text)));

    private static bool Volatile((Option<string> Section, string Key) key) => key.Section.IsNone && key.Key is Order or DerivedFrom;

    private static IO<Guid> Imported(Guid id, HashMap<(Option<string> Section, string Key), string> table) =>
        from deleted in IO.lift(() => ignore(DisplayModeDescription.DeleteDisplayMode(id)))
        from imported in Scoped(file =>
            from written in IO.lift(() => Ini.Write(file, id, table))
            from read in IO.lift(Conversions.Required(Conversions.Present(DisplayModeDescription.ImportFromFile(file, interactive: false))))
            select read)
        select imported;

    private static IO<Seq<Guid>> Retired(Seq<Guid> written, Seq<(Guid Id, Option<Guid> Successor)> candidates) =>
        from owned in Products.Each(candidates.Map(static mode =>
            from live in Keys(mode.Id)
            from recorded in Recorded(mode.Id).Read
            select Conversions.Present(Unedited(recorded, live), mode)))
        let retired = owned.Somes()
        from moves in Products.Each(retired.Map(static mode => mode.Successor.Match(
            Some: successor => IO.pure((mode.Id, successor)),
            None: Keys(mode.Id).Bind(table => IO.lift(Conversions.Required(table.Find((None, DerivedFrom)).Bind(parseGuid)).Map(source => (mode.Id, source)))))))
        from moved in Reassigned(toHashMap(written.Map(static id => (id, id))).AddOrUpdateRange(moves))
        from deleted in Products.Each(retired.Map(static mode =>
            from removed in Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(mode.Id))
            from forgotten in SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D"))
            from unrecorded in Recorded(mode.Id).Write(None)
            select unit))
        select retired.Map(static mode => mode.Id);

    // --- [FILES]

    public static IO<HashMap<(Option<string> Section, string Key), string>> Keys(Guid id) => With(id, Exported);

    private static IO<HashMap<(Option<string> Section, string Key), string>> Exported(DisplayModeDescription mode) =>
        Scoped(file =>
            from exported in Products.Accepted(() => DisplayModeDescription.ExportToFile(mode, file))
            from table in IO.lift(() => Ini.Read(file))
            select table);

    private static IO<T> Scoped<T>(Func<OutputPath, IO<T>> body) =>
        IO.lift(static () => Directory.CreateTempSubdirectory(nameof(DisplayModes))).Bind(folder =>
            IO.lift(() => OutputPath.Of(Path.Join(folder.FullName, $"{nameof(DisplayModes)}.ini"))).Bind(body)
                .Finally(IO.lift(() => folder.Delete(recursive: true))));

    // --- [HOLDERS]

    private static IO<Unit> Reassigned(HashMap<Guid, Guid> moves) =>
        IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())).Bind(documents => Products.Each(documents.Map(doc => Reassigned(doc, moves)))).Map(unit);

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) =>
        moves.Filter(static (source, target) => source != target) switch {
            var moved =>
                from overrides in moved.IsEmpty ? IO.pure(HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>()) : Overrides(doc, moved)
                from written in Products.Each(Seq(
                    Viewports.Edit(
                        doc,
                        new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                        viewport => Shown(viewport).Bind(id => moves.Find(id)).Match(
                            Some: target => With(target, mode => IO.lift(() => { viewport.DisplayMode = mode; })),
                            None: static () => IO.pure(unit)),
                        new RedrawPolicy.AllViews(Deferred: true)).Map(unit),
                    when(!moved.IsEmpty, Products.Each(Seq(
                        NamedViews.Reassigned(doc, moved),
                        AttributeEdits.Modify(doc, toSeq(overrides.Values).Map(static row => row.Found), found => [Rows.Write<ObjectAttributes>(staged =>
                                Products.Each(overrides[found.Id].Rows.Map(held => DisplayModeRules.SetDisplayModeOverride(staged, held.Slot, held.Target))).Map(unit)).Write],
                            quiet: true).Map(unit),
                        Animations.Reassigned(doc, moved))).Map(unit)).As()))
                select unit,
        };

    [SupportedOSPlatform("macos27.0")]
    private static IO<HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>> Overrides(RhinoDoc doc, HashMap<Guid, Guid> moved) =>
        from slots in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true))
            .Map(static rows => (Seq(Guid.Empty) + rows.Map(static row => row.Viewport.Id)).Strict()).Bracket()
        from candidates in new ObjectTarget.Lookup(static table => table.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true }))
            .Objects(doc)
        from overridden in candidates.TraverseM(found => Overridden(doc, found.Id, slots, moved).Map(rows => (Found: found, Rows: rows))).As()
        select toHashMap(overridden.Filter(static row => !row.Rows.IsEmpty).Map(static row => (row.Found.Id, row)));

    [SupportedOSPlatform("macos27.0")]
    private static IO<Seq<(Guid Slot, Guid Target)>> Overridden(RhinoDoc doc, Guid id, Seq<Guid> slots, HashMap<Guid, Guid> moved) =>
        slots.TraverseM(slot => DisplayModeRules.FindDisplayMaterial(doc, id, slot).Map(held => held.Bind(mode => moved.Find(mode)).Map(target => (Slot: slot, Target: target)))).As()
            .Map(static rows => rows.Somes().Strict());

    private static Option<Guid> Shown(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return Optional(mode).Map(static held => held.Id);
    }

    // --- [SIGNALS]

    private static readonly Atom<Option<Guid>> Raised = Atom(Option<Guid>.None);

    private static readonly HostEvent<DisplayModeChangedEventArgs> DisplayModeChanged =
        Subscriptions.Inline<DisplayModeChangedEventArgs>(static h => DisplayPipeline.DisplayModeChanged += h, static h => DisplayPipeline.DisplayModeChanged -= h);

    public static HostEvent<Guid> Changed { get; } = Subscriptions.Merged(
        Subscriptions.Changed(Raised).Choose(identity),
        DisplayModeChanged.Choose(static args => Conversions.Present(!Switched(args), args.ChangedDisplayModeId)));

    public static DocumentEvent<DisplayModeChangedEventArgs> Switches { get; } =
        DisplayModeChanged.Choose(static args => Conversions.Present(Switched(args), args)).Documents(static args => args.RhinoDoc);

    private static bool Switched(DisplayModeChangedEventArgs args) =>
        Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Shown(viewport) == Some(args.ChangedDisplayModeId));

    private static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(Raised.Swap(_ => Some(id))));

    // --- [TABLES]

    public static IO<TValue> With<TValue>(Guid id, Func<DisplayModeDescription, IO<TValue>> body) =>
        use(Products.Of(() => DisplayModeDescription.GetDisplayMode(id))).Bind(body).Bracket();

    // --- [MATERIALS]

    private static readonly Seq<TextureType> Slotted = [TextureType.Bitmap, TextureType.Emap, TextureType.Transparency];

    public static Fin<Unit> CopyFrom(DisplayAttributeMaterial slot, Material material) =>
        Conversions.Rows(material.GetTextures()) switch {
            var textures => Products.Each(textures, static (texture, index) => Fault.Unless(Slotted.Exists(type => type == texture.TextureType), RhinoReason.Unsupported, texture.TextureType, index))
                .Bind(_ => Copied(slot, material, textures)),
        };

    private static Fin<Unit> Copied(DisplayAttributeMaterial slot, Material material, Seq<Texture> textures) {
        (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
            (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting);
        return Products.Each(Slotted, (type, index) => textures.Find(texture => texture.TextureType == type).Match(
            Some: texture => Fault.Unless(slot.SetTexture(texture, type), RhinoReason.Declined, type, index),
            None: () => ignore(slot.RemoveTexture(type)))).Map(static _ => unit);
    }
}
