using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Repairs;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.NodeGraphs;
using Rasm.Skia.Sessions;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialEntry(Guid Id, string Name, string Kind, string Tags, uint Hash, bool Editable, Option<MaterialFinish> Finish) {
    internal int Uses { get; init; }
    internal bool IsShared { get; private init; } = true;
    internal bool IsCurrent { get; init; } = true;

    internal static MaterialEntry Of(RenderMaterial material)
        => new(material.Id, material.Name, material.TypeName, material.Tags, material.RenderHash,
            material is DesignMaterial || material.TypeId == ContentUuids.PhysicallyBasedMaterialType,
            Optional(material as DesignMaterial).Bind(static design => design.Binding.Read().ToOption())) { IsShared = material is not IAppearanceContent { Follows.IsSome: true } };

    internal Key Key => Item.KeyOf(Id);

    internal IO<RenderMaterial> Content(RhinoDoc doc) => Calls.Of(() => doc.RenderMaterials.Find(Id)).OnMainThread;
    internal IO<DesignMaterial> Design(RhinoDoc doc) => Content(doc).Bind(content => IO.lift(Conversions.Cast<DesignMaterial>(content, Id)));
}

internal sealed record SelectedSurface(
    SurfaceTarget Target, HashMap<ComponentIndex, Guid> Materials, BoundingBox Bounds, Guid Layer, string LayerName, Option<string> Block) {
    internal bool IsFormed { get; private init; }
    internal (uint Shape, Seq<UInt128> Lying) Revision { get; private init; }

    internal static IO<SelectedSurface> Read(RhinoDoc doc, SurfaceTarget target)
        => (from materials in target.Materials(doc)
            from owner in Calls.Of(() => doc.Objects.FindId(target.Object))
            from face in use(() => target.Face.IsSet ? new ObjRef(doc, target.Object, target.Face) : new ObjRef(doc, target.Object))
            from laid in TexturePlacement.Read(owner)
            from lying in laid.MapM(static placement => placement.Digest)
            let layer = doc.Layers[owner.Attributes.LayerIndex]
            let whole = owner.Geometry.GetBoundingBox(accurate: false)
            let bounds = Optional(face.Geometry()).Filter(_ => target.Face.IsSet).Map(static part => part.GetBoundingBox(accurate: false))
                .Filter(static box => box.IsValid).IfNone(whole)
            let formed = toHashMap(toSeq(materials.AsIterable()).Choose(row => Optional(doc.RenderMaterials.Find(row.Value)).Filter(ObjectForming.IsFormed)
                .Map(held => (row.Key, Design: Optional(held as IAppearanceContent).Bind(static content => content.Follows)))))
            select new SelectedSurface(target, materials.Map((face, id) => formed.Find(face).Bind(identity).IfNone(id)), bounds, layer.Id, layer.Name,
                Optional(owner as InstanceObject).Map(static instance => instance.InstanceDefinition.Name)) { IsFormed = formed.ContainsKey(target.Face), Revision = (owner.RuntimeSerialNumber, lying) }).Bracket();

    internal Option<Guid> Material => Materials.Find(Target.Face);
}

internal closed record Subject(Guid Id) {
    internal sealed record Stored(Guid Id) : Subject(Id);

    internal sealed record Draft(Guid Id, MaterialAppearance Appearance, Option<string> Name) : Subject(Id) {
        public Option<uint> Hash { get; init; }
    }
}

internal sealed record Candidate(Option<Subject> Subject = default) {
    public Option<MaterialEntry> Entry { get; init; }
    internal Option<MaterialFinish> Source { get; init; }
    internal bool NeedsRenewal { get; init; }
    public Option<MaterialAppearance> Appearance { get; init; }
    public Option<string> Name { get; init; }

    internal string Title => (Name || Appearance.Map(static held => held.Title)).IfNone("No material");
    internal Option<MaterialFinish> Finish => Appearance.Bind(static held => Optional(held as MaterialFinish));
    internal Option<PhysicalMaterial> Physical => Appearance.Bind(static held => Optional(held as PhysicalMaterial));

    internal IO<MaterialAppearance> Wearable(RhinoDoc doc, Option<MaterialPlacement> placement = default)
        => Entry.Filter(_ => placement.ForAll(static place => place.Shape is TextureMappingType.None || place.Channel.IsSome)).Match(
            Some: entry => entry.Content(doc).Map<MaterialAppearance>(static content => new StoredMaterial(content)),
            None: () => IO.lift(Appearance.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialAppearance)))));
}

internal sealed record Workbench {
    public Option<Subject> Subject { get; init; }
    public Option<Subject> Tried { get; init; }
    public Option<Subject> Hovered { get; init; }
    public Option<Comparison> Compared { get; init; }
    public Option<(Reach Reach, MaterialTarget Target, Option<MaterialPlacement> Placement)> Aimed { get; init; }
    public bool Original { get; init; }
    public Option<Reach> Reach { get; init; }
    public bool ReplacesFaces { get; init; }
    public MaterialQuery Gallery { get; init; } = new();
    public TextureMappingType Shape { get; init; }
    public bool SizesAtPick { get; init; } = true;
    public Option<SettingOut> SettingOut { get; init; }
    public bool Guided { get; init; }
    public Option<MaterialProperty> Colored { get; init; }
    public Repairing Repair { get; init; } = new();
    public Option<PickedUnit> Picked { get; init; }
    public Option<CellPen<string>> Pen { get; init; }
    public GraphView Graph { get; init; } = new();
    public Laying Laying { get; init; } = new();
    public HashSet<Key> Locked { get; init; } = [];
    public Option<LotColors> Colors { get; init; }
    public Option<WallOrder> Order { get; init; }
    public PackOrder Packs { get; init; } = new();
    public DeliverySettings Delivery { get; init; } = new();
    public bool CutsAlone { get; init; } = true;
    public Option<string> Drawn { get; init; }
    public bool Clears { get; init; }

    internal int Revision { get; init; }

    internal RenderMaterial.AssignToSubFaceChoices Faces => ReplacesFaces ? RenderMaterial.AssignToSubFaceChoices.Remove : RenderMaterial.AssignToSubFaceChoices.Keep;
    internal Workbench Laid => this with { SettingOut = None, Compared = Compared.Map(static held => held.Beside.IsSome ? held with { Division = None } : held) };

    internal Workbench With(Option<Subject> subject, Option<Comparison> compared = default) => this with {
        Subject = subject,
        Compared = compared,
        Tried = None,
        Hovered = None,
        Aimed = None,
        Original = false,
        Colors = None,
        Order = None,
        Picked = None,
        Pen = None,
        Repair = Repair with { Chosen = None },
        Graph = Graph.Rested,
        Laying = Laying.Rested(),
    };

    internal Workbench Comparing(Subject other, bool leads = false) => this with { Compared = Some(new Comparison(other) { OtherLeads = leads }), Tried = None, Hovered = None };
    internal Workbench Divided(Option<Division> division) => this with { Compared = Compared.Map(held => held with { Division = division }) };
}

internal sealed record StudioState {
    private sealed record Scene(DocumentUnits Units, Seq<SelectedSurface> Selected);

    private sealed class Session(RhinoDoc doc) : IDisposable {
        private sealed record Kept(Option<Scene> Scene = default, HashMap<MaterialTarget, Seq<ReachedSurface>> Reached = default) {
            public HashMap<Option<Guid>, Seq<(PlacedObject Placed, MaterialOverrides Overrides)>> Walls { get; init; }
        }

        private static readonly ReadModel<Seq<(Guid Id, MaterialEntry Row)>> s_materials = Contents.Rows<RenderMaterial, MaterialEntry>(MaterialEntry.Of);
        private static readonly ReadModel<Seq<(Guid Id, string Name)>> s_layers = new(DocumentEvents.LayersChanged.Marks() + DocumentEvents.UndoRedone.Marks(),
            static doc => Layers.Table.Rows(doc).Map(static rows => rows.Map(static layer => (layer.Id, layer.FullPath)).Strict()));

        private readonly Atom<Option<Atom<Kept>>> _kept = Atom(Option<Atom<Kept>>.None);

        internal Atom<Workbench> Bench { get; } = Atom(new Workbench());
        internal Atom<Option<StudioState>> Drafting { get; } = Atom(Option<StudioState>.None);
        internal Atom<bool> Visible { get; } = Atom(value: false);
        internal Atom<ViewLine> Line { get; } = Atom(ViewLine.Middle);
        internal GraphLayoutSession Layout { get; } = new();

        public void Dispose() => Layout.Dispose();

        internal HostEvent<Unit> Changes => HostEvent.Of(Bench).Signal() + Edited + MaterialGallery.Changed(doc) + Building.Changed(doc) + HostEvent.Of(UnfoldedPlacement.Stale(doc).Changed).Signal()
            + s_materials.Changed(doc).Signal() + s_layers.Changed(doc).Signal() + Viewports.ModeSwitched.In(doc).Signal()
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler).Signal();

        internal IO<Unit> Watched => Edited.Within(_ => _kept.SwapIO(static held => held.Map(static _ => Atom(new Kept()))).Map(unit))
            >> Scopes.Acquired(_kept.SwapIO(static _ => Some(Atom(new Kept()))).Map(unit), _ => _kept.SwapIO(static _ => None).Map(unit));

        internal IO<StudioState> Read => _kept.ValueIO.Bind(Loaded).OnMainThread;

        private IO<StudioState> Loaded(Option<Atom<Kept>> active) {
            return from scene in Cached(static held => held.Scene, () =>
                    from targets in SurfaceTarget.Selected(doc)
                    from selected in targets.MapM(target => SelectedSurface.Read(doc, target))
                    from units in DocumentUnits.Read(doc)
                    select new Scene(units, selected), static (held, scene) => held with { Scene = Some(scene) })
                   from stored in s_materials.State(doc).Read
                   from bench in Bench.ValueIO
                   from layers in bench.Guided ? s_layers.State(doc).Read : IO.pure(Seq<(Guid Id, string Name)>())
                   let model = new StudioState(doc, this, scene, stored.Map(static held => held.Row).Filter(static entry => entry.IsShared).Strict()) { Bench = bench with { SettingOut = bench.SettingOut.Filter(held => held.Units == scene.Units.Length) } }
                   from held in model.Resolved(bench.Subject)
                   from rival in bench.Compared.Traverse(compared => model.Resolved(compared.Other)).As()
                   from tried in (bench.Hovered || bench.Tried).Traverse(subject => model.Resolved(subject)).As()
                   from gallery in MaterialGallery.Read(doc)
                   from measured in Building.Read(doc)
                   from site in Building.Site(doc)
                   from stretched in UnfoldedPlacement.Stale(doc).Read
                   from realtime in IO.lift(() => doc.Views.ActiveView?.RealtimeDisplayMode is not null)
                   let state = model with { Held = held, Edited = held, Rival = rival, Tried = tried, Gallery = gallery, Measured = measured, Site = site, ShelterLayers = layers, Stretched = stretched, Realtime = realtime }
                   from reached in Conversions.Present(state.Differs, state).Bind(static shown => shown.Bench.Aimed.Map(static over => over.Target)
                       || shown.Bench.SettingOut.Bind(static held => held.Walls()) || shown.Reach.Target(shown)).Match(
                       Some: Reached, None: static () => IO.pure(Seq<ReachedSurface>()))
                   from walls in Walls(state)
                   select state with { Reached = reached, Walls = walls };

            IO<T> Cached<T>(Func<Kept, Option<T>> find, Func<IO<T>> read, Func<Kept, T, Kept> put) where T : notnull
                => active.Match(
                    Some: cache => cache.ValueIO.Bind(held => find(held).Match(Some: IO.pure,
                        None: () => read().Bind(value => cache.SwapIO(now => put(now, value)).Map(_ => value)))),
                    None: read);

            IO<Seq<ReachedSurface>> Reached(MaterialTarget target)
                => Cached(held => held.Reached.Find(target), () => target.Reached(doc), (held, rows) => held with { Reached = held.Reached.AddOrUpdate(target, rows) });

            IO<Seq<(PlacedObject Placed, MaterialOverrides Overrides)>> Walls(StudioState state) {
                Option<Guid> worn = state.Stored.Map(static entry => entry.Id);
                return Cached(held => held.Walls.Find(worn), () =>
                    from selected in Reached(new MaterialTarget.Surfaces(state.Targets))
                    from wearing in worn.Traverse(id => Reached(new MaterialTarget.Uses(id))).As()
                    from rows in MaterialOverrides.Read((selected + wearing.IfNone([])).Map(static row => row.Placed).Strict())
                    select rows, (held, rows) => held with { Walls = held.Walls.AddOrUpdate(worn, rows) });
            }
        }

        internal IO<Unit> Write(Commit<StudioState> commit)
            => (from held in Read
                from next in IO.lift(held.Changed(commit))
                from closed in BondEditor.Closed(held, next).Traverse(static work => work).As()
                from current in closed.IsSome ? Read : IO.pure(held)
                from applied in IO.lift(closed.Match(
                    Some: finish => from same in Fault.Unless(current.Held.Subject == held.Held.Subject && current.Finish == held.Finish
                                        && current.Selected == held.Selected, RhinoReason.Mismatched, held.Identity)
                                    from changed in current.Changed(commit)
                                    from unchanged in Fault.Unless(changed.Finish == next.Finish, RhinoReason.Mismatched, commit.Name)
                                    select changed.With(finish),
                    None: () => next))
                from saved in current.Write(commit, applied).OnMainThread
                select saved).OnMainThread;

        private HostEvent<Unit> Edited => DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.AttributesChanged.In(doc).Signal() + DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.UnitsChanged.In(doc).Signal()
            + DocumentEvents.MappingChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal() + DocumentEvents.ObjectMappingChanged.In(doc).Signal()
            + DocumentEvents.ObjectReplaced.In(doc).Signal() + DocumentEvents.ObjectDeleted.In(doc).Signal()
            + DocumentEvents.ContentsChanged.In(doc).Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, unit))
            + DocumentEvents.UndoRedone.In(doc).Choose(static change => Conversions.Present(change.Stepped, unit));
    }

    internal static StateScope<StudioState, MaterialDesign> Designed { get; } = new(static state => state.Finish.Map(static finish => finish.Design)) {
        Write = Some<Func<StudioState, MaterialDesign, Fin<StudioState>>>(static (state, design) =>
            state.RequiredFinish.Map(finish => state.With(finish with { Design = design }))),
    };

    private Session Current { get; }
    internal GraphLayoutSession Layout => Current.Layout;
    internal RhinoDoc Document { get; }
    internal DocumentUnits Units { get; }
    internal Seq<SelectedSurface> Selected { get; }
    internal Seq<(Guid Id, string Name)> ShelterLayers { get; private init; }
    internal Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Walls { get; private init; }
    internal Seq<MaterialEntry> Materials { get; }
    internal Option<MaterialEntry> Worn { get; }
    internal Candidate Held { get; private init; } = new();
    internal Candidate Edited { get; init; } = new();
    internal Option<Candidate> Rival { get; private init; }
    internal Option<Candidate> Tried { get; private init; }
    internal GalleryContents Gallery { get; private init; } = new();
    internal BuildingReading Measured { get; private init; } = BuildingReading.Empty;
    internal BuildingSite Site { get; init; } = new();
    internal Seq<Guid> Stretched { get; private init; }
    internal Seq<ReachedSurface> Reached { get; private init; }
    internal bool Realtime { get; private init; }
    public Workbench Bench { get; init; } = new();

    private StudioState(RhinoDoc document, Session session, Scene scene, Seq<MaterialEntry> materials) {
        (Document, Current, Units, Selected, Materials) = (document, session, scene.Units, scene.Selected, materials);
        Worn = Selected.Head.Bind(static row => row.Material).Filter(id => Selected.ForAll(row => row.Material == Some(id))).Bind(Stands);
    }

    internal Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Laid => Walls.Filter(wall => IsSelected(wall.Placed)).Strict();
    internal Option<WallOrder> Order => Bench.Order.Filter(order => Finish.Exists(finish => order.Of == SelectedWalls.Of(this, finish)));
    internal Option<Photo> Photo => Gallery.Photo.Filter(photo => Bench.Gallery.Photo.Exists(region => region.File == photo.File));
    internal Key Identity => Held.Subject.Map(static subject => Item.KeyOf(subject.Id)).IfNone(static () => new Key.Named(nameof(Worn)));
    internal Option<MaterialAppearance> Appearance => Edited.Appearance;
    internal Option<string> Name => Edited.Name;
    internal string Title => Edited.Title;
    internal Option<MaterialEntry> Stored => Held.Entry;
    internal Option<MaterialFinish> Finish => Edited.Finish;
    internal Fin<MaterialFinish> RequiredFinish => Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)));
    internal Option<double> Age => Finish.Bind(static finish => RepairPlan.Clock(finish.Design)).Map(static clock => (double)clock.value.X);
    internal Option<PhysicalMaterial> Physical => Edited.Physical;
    internal Option<ViewLine> Split => Bench.Compared.Bind(static held => held.Split);
    internal Option<MaterialTarget> Beside => Bench.Compared.Bind(static held => held.Beside);
    private Option<Candidate> InPlace => Tried || Rival.Filter(_ => Bench.Compared.Exists(static held => held is { OtherLeads: true, Division.IsNone: true }));
    internal Candidate Shown => InPlace.IfNone(Edited);
    internal bool IsDraft => Held.Subject.Exists(static subject => subject is Subject.Draft);
    private bool IsWorn => Shown.Entry.IsSome && Shown.Entry.Map(static entry => entry.Id) == Worn.Map(static entry => entry.Id);
    internal bool HasMaps => Finish.IsSome || Physical.Exists(static held => !held.Textures.IsEmpty);

    internal Option<string> Unformed => Conversions.Present(DesignMaterial.Forming.IsFail && !Shown.Entry.Exists(static entry => entry.IsCurrent),
        "Saved. The wall shows it once this model is opened where materials can form.");

    internal Seq<SurfaceTarget> Targets => Selected.Map(static row => row.Target).Strict();
    internal HashSet<Guid> Wearing => toHashSet(Selected.Bind(static row => toSeq(row.Materials.Values)));
    internal Reach Reach => (Bench.Aimed.Map(static over => over.Reach) || Bench.Reach.Filter(held => held.Target(this).IsSome) || Reach.Offered(this).Head).IfNone(Reach.Objects);
    internal Fin<MaterialTarget> Target => Reach.Target(this).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget)));

    private bool IsSelected(PlacedObject placed) => Selected.Exists(row => row.Target.Object == placed.Owner.Id);
    internal Option<MaterialEntry> Stands(Guid material) => Materials.Find(entry => entry.Id == material);

    private IO<Candidate> Resolved(Option<Subject> subject)
        => subject.Match(
            Some: held => held is Subject.Draft draft ? IO.pure(new Candidate(draft) { Appearance = Some(draft.Appearance), Name = draft.Name }) : Read(Stands(held.Id)),
            None: () => Read(Worn));

    private IO<Candidate> Read(Option<MaterialEntry> found)
        => found.Match(Some: entry =>
            from content in entry.Content(Document)
            from uses in Contents.Uses(Document, entry.Id)
            from appearance in MaterialAppearance.Read(content)
            select new Candidate(new Subject.Stored(entry.Id)) {
                Source = appearance is PhysicalMaterial ? MaterialFinish.Of(content).ToOption().Bind(identity) : None,
                NeedsRenewal = content is DesignMaterial { IsFromAnotherVersion: true },
                Entry = Some(entry with { Uses = uses, IsCurrent = content is not DesignMaterial { IsFormed: false } }), Appearance = Some(appearance), Name = Some(entry.Name),
            }, None: static () => IO.pure(new Candidate()));

    // --- [SESSIONS]

    internal static IO<StudioState> Read(RhinoDoc doc) => Mounted(doc).Read;
    internal static IO<bool> Visible(RhinoDoc doc) => Mounted(doc).Visible.ValueIO;

    internal static StateSource<StudioState> Source(RhinoDoc doc) {
        Session session = Mounted(doc);
        return new(session.Read.Map(static state => Seq(new Entry<StudioState>(state.Identity, state))),
            (session.Changes + HostEvent.Of(session.Layout.State.Changed).Signal()).Signal(perTurn: true).Feed, session.Write);
    }

    internal static IO<Unit> Drafted(RhinoDoc doc, Option<(Option<HashSet<Key>> Selection, StudioState Value)> draft)
        => Mounted(doc).Drafting.SwapIO(_ => draft.Map(static held => held.Value)).Map(unit);

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> view) {
        Session session = Mounted(doc);
        return from watched in session.Watched
               from shownFirst in DesignMaterial.Preview(doc)
               from shownBeside in DesignMaterial.Preview(doc)
               from gallery in MaterialGallery.Follow(doc, session.Bench)
               from guided in Building.Follow(doc)
               let shown = from visible in view.Read.Bind(held => session.Visible.SwapIO(_ => held.Exists(static panel => !panel.Hidden)))
                           from held in session.Drafting.ValueIO
                           from state in held.Match(Some: IO.pure, None: () => session.Read)
                           from asked in Building.Ask(doc, visible && state.Bench.Guided ? state.Targets : [])
                           from moved in state.Split.Traverse(split => session.Line.SwapMaybeIO(line => Conversions.Present(line != split, split))).As()
                           from drawn in Seq((Preview: shownFirst, Next: state.OnReach, Other: false), (Preview: shownBeside, Next: state.OnOther, Other: true))
                               .IterM(half => half.Next.Filter(_ => visible && !state.Bench.Original).Match(
                                   Some: next => half.Preview.Show(next.Appearance, next.Target, next.Placement, state.Side(half.Other)),
                                   None: () => half.Preview.Clear))
                           select unit
               from followed in (session.Changes + HostEvent.Of(session.Drafting).Signal() + HostEvent.Of(view.Changed).Signal()).Signal(perTurn: true).Within(_ => shown)
               from opened in shown
               from closed in Scopes.Released(session.Visible.SwapIO(static _ => false).Map(unit))
               select unit;
    }

    private static Session Mounted(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(StudioState), static owner => new Session(owner));

    // --- [PREVIEW]

    internal bool IsPreviewed => !Bench.Original && (OnReach.IsSome || OnOther.IsSome);

    internal bool Differs => Shown.Appearance.IsSome && (Bench.Aimed.IsSome || Bench.SettingOut.IsSome || Shown.Entry.IsNone
        || (InPlace.IsSome ? !IsWorn : Appearance != Held.Appearance || (!IsWorn && !Selected.IsEmpty)));

    private Option<(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement)> OnReach
        => Shown.Appearance.Filter(_ => Differs).Bind(appearance =>
            Bench.Aimed.Map(over => (Appearance: appearance, over.Target, over.Placement))
            || Bench.SettingOut.Bind(held => held.Walls(Beside).Map(target => held.On(appearance, target)))
            || Showing.Map(target => (Appearance: appearance, Target: target, Placement: Option<MaterialPlacement>.None)));

    private Option<(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement)> OnOther
        => from wall in Beside || Split.Bind(_ => Bench.SettingOut.Bind(static held => held.Walls()) || Showing)
           from other in Rival
           from appearance in other.Appearance
           select Bench.SettingOut.Map(held => held.On(appearance, wall)).IfNone((appearance, wall, Option<MaterialPlacement>.None));

    private Option<(Atom<ViewLine> Line, bool Opposite)> Side(bool other)
        => Bench.Compared.Filter(held => held.Split.IsSome && Rival.IsSome).Map(held => (Current.Line, other == held.OtherLeads));

    private Option<MaterialTarget> Showing
        => (InPlace.IsNone && IsWorn) || Selected.IsEmpty ? (Stored || Worn).Map<MaterialTarget>(static entry => new MaterialTarget.Uses(entry.Id)) : Reach.Target(this);

    // --- [EDITS]

    internal IO<Unit> Commit(string label, Func<StudioState, Fin<StudioState>> change) => Current.Write(new(label, change) { Selection = Some(HashSet(Identity)) });

    internal static IO<Unit> Bring(RhinoDoc doc, Func<Workbench, Workbench> change) => Mounted(doc).Bench.SwapIO(change).Map(unit);
    internal IO<Unit> Bring(Func<Workbench, Workbench> change) => Bring(Document, change);

    internal IO<Unit> SetOut(string label, Func<Workbench, Fin<Workbench>> change) {
        return (from bench in Current.Bench.ValueIO
                from proposed in IO.lift(change(bench))
                let prior = bench.SettingOut
                let next = proposed.SettingOut
                from applied in Current.Bench.SwapMaybeIO(now => Conversions.Present(now == bench, proposed))
                from written in IO.lift(Fault.Unless(applied == proposed, RhinoReason.Mismatched, Identity))
                from registered in prior.Map(static held => held.Stated) == next.Map(static held => held.Stated) ? unitIO
                    : UndoRecords.Register(Document, label, Restore(prior.Map(static held => held.Rested())), Restore(next))
                select registered).OnMainThread;

        IO<Unit> Restore(Option<SettingOut> held) => Bring(now => now with { SettingOut = held });
    }

    internal Widget Brought<T>(object identity, IO<T> read, Func<Workbench, T, Workbench> kept) where T : notnull
        => Widget.Deferred((Bench.Subject, identity), read.Bind(held => Current.Bench.SwapMaybeIO(bench =>
            bench.Subject == Bench.Subject ? Some(kept(bench, held)) : None).Map(_ => held)), static _ => Widget.Empty, requiredForPresentation: false);

    internal Widget Picking(object identity, SurfaceTool tool, Func<Workbench, Workbench> ended)
        => Widget.Deferred(identity, tool.Hold(Document, Bring(ended)).Map(static _ => Widget.Empty), requiredForPresentation: false);

    internal IO<Unit> Take(string label, Option<Subject> next) => Take(Document, label, next);

    private static IO<Unit> Take(RhinoDoc doc, string label, Option<Subject> next, Option<Comparison> compared = default)
        => Mounted(doc).Bench.ValueIO.Bind(bench => bench.Subject.Exists(static held => held is Subject.Draft) || doc.UndoRecordingIsActive
            ? UndoRecords.Write(doc, label, IO.pure((bench.Subject, bench.Compared)),
                pair => Bring(doc, held => held.With(pair.Subject, pair.Compared)), (Subject: next, Compared: compared))
            : Bring(doc, held => held.With(next, compared))).OnMainThread;

    internal StudioState With(MaterialAppearance appearance) => this with { Edited = Edited with { Appearance = Some(appearance) } };
    internal StudioState With(Func<Workbench, Workbench> change) => this with { Bench = change(Bench) };

    internal StudioState With(Func<PlacedObject, MaterialOverrides, MaterialOverrides> change, bool everywhere = false)
        => this with { Walls = Walls.Map(wall => everywhere || IsSelected(wall.Placed) ? wall with { Overrides = change(wall.Placed, wall.Overrides) } : wall).Strict() };

    internal static IO<Unit> Renamed(RenderMaterial content, string name)
        => Contents.Edit(content, Step.Write<RenderContent>(held => IO.lift(() =>
            held.SetName(name.Trim(), renameEvents: true, ensureNameUnique: true)))).Map(unit);

    internal static IO<Unit> Draft(RhinoDoc doc, MaterialAppearance appearance, Option<string> name = default)
        => IO.lift(Guid.NewGuid).Bind(id => Open(doc, new Subject.Draft(id, appearance, name)));

    internal static IO<Unit> Open(RhinoDoc doc, Subject subject, Option<string> sought = default)
        => Take(doc, $"Open {(subject is Subject.Draft { Name: var name, Appearance: var appearance } ? name.IfNone(appearance.Title) : "Material")}", subject)
            >> StudioPanel.Open(doc, StudioTools.Edit, sought);

    private Fin<StudioState> Changed(Commit<StudioState> commit)
        => commit.Selection.Filter(keys => !keys.Contains(Identity)).Match(
            Some: static keys => Fault.Of(RhinoReason.Missing, keys),
            None: () => commit.Change(Identity, this).MapFail(StateEditor.Refusal));

    private IO<Unit> Write(Commit<StudioState> commit, StudioState next) {
        string label = commit.Name;
        IO<Unit> written = Current.Bench.ValueIO.Bind(bench => (bench.Subject == Bench.Subject, Bench == next.Bench) switch {
            (false, _) => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, Identity)),
            (true, true) => unitIO,
            (true, false) when Bench.Subject != next.Bench.Subject => Take(Document, label, next.Bench.Subject, next.Bench.Compared),
            (true, false) => SetOut(label, now => now == Bench ? next.Bench : (this with { Bench = now }).Changed(commit).Map(static changed => changed.Bench)),
        })
            >> when(Site != next.Site, Building.Place(Document, label, next.Site)).As()
            >> when(Appearance != next.Appearance || Name != next.Name, next.Appearance.Traverse(appearance => Stored.Match(
                Some: entry => Commits.Commit(Document, label, entry.Content(Document).Bind(content =>
                    when(Appearance != next.Appearance, appearance.Write(content)).As()
                    >> when(Name != next.Name, next.Name.Traverse(name => Renamed(content, name)).As().Map(unit)).As())).Map(unit),
                None: () => UndoRecords.Write(Document, label, Current.Bench.ValueIO.Map(static bench => bench.Subject),
                    subject => Bring(bench => bench with { Subject = subject }),
                    next.Bench.Subject.Map(subject => subject is Subject.Draft draft ? draft with { Appearance = appearance, Name = next.Name } : subject)))).As().Map(unit)).As();
        Seq<(PlacedObject Placed, MaterialOverrides Overrides)> changed = next.Walls.Zip(Walls).Filter(static row => row.First.Overrides != row.Second.Overrides).Map(static row => row.First).Strict();
        IO<Unit> whole = Bench.SettingOut != next.Bench.SettingOut && Appearance != next.Appearance ? Commits.Commit(Document, label, written) : written;
        return changed.IsEmpty ? whole : Building.Write(this, label, changed, whole);
    }

    // --- [DOCUMENT]

    internal Fin<IO<Unit>> Applied => Bench.SettingOut.IsSome ? Placement.Accepted(this) : Target.Map(target => Assign(Shown, target));

    internal IO<Unit> Assign(Subject subject, MaterialTarget target) => Resolved(subject).Bind(candidate => Assign(candidate, target));

    internal IO<Unit> Assign(Candidate candidate, MaterialTarget target, Option<MaterialPlacement> placement = default)
        => candidate.Wearable(Document, placement).Bind(appearance => Commits.Commit(Document, candidate.Title,
            target.Assign(Document, appearance, placement, candidate.Name).Bind(material => Take(candidate.Title, new Subject.Stored(material.Id)))));

    internal Subject Known(Subject subject)
        => subject is Subject.Draft { Appearance: var appearance, Name: var name, Hash: var hash }
            ? Materials.Find(entry => name == Some(entry.Name) && (appearance is MaterialFinish finish ? entry.Finish == Some(finish) : hash == Some(entry.Hash)))
                .Map<Subject>(static entry => new Subject.Stored(entry.Id)).IfNone(subject) : subject;

    internal IO<Unit> Keep
        => (from appearance in Held.Wearable(Document)
            from material in Contents.Pending(appearance.Create(Document, Name))
            from added in Commits.Commit(Document, $"Add {Title}", Contents.Attach(Document, material) >> Take(Title, new Subject.Stored(material.Id)))
            select unit).Bracket().OnMainThread;

    internal IO<Unit> Refresh
        => Bring(static bench => bench with { Revision = bench.Revision + 1 }) >> Stored.Traverse(entry => entry.Design(Document).Bind(static material => material.Prepare())).As().Map(unit);

    internal IO<Unit> Mapped(Func<PhysicalMaterial, PhysicalMaterial> change)
        => Commit("Set texture maps", state => state.Physical.ToFin(Fault.Of(RhinoReason.Missing, nameof(PhysicalMaterial))).Map(held => state.With(change(held))));

    internal static IO<Unit> Copied(RhinoDoc doc, RenderMaterial original)
        => (from copy in Scopes.Acquired(Contents.Create(doc, new ContentSource.Physical(original)))
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(copy, original.Id))
            from physical in PhysicalMaterial.Read(material)
            from opened in Draft(doc, physical, Conversions.Present(original.Name))
            select unit).Bracket().OnMainThread;

    internal static IO<Unit> Picked(RhinoDoc doc, RenderMaterial material)
        => MaterialEntry.Of(material) switch {
            { Editable: true } entry => Open(doc, new Subject.Stored(entry.Id)),
            _ => Copied(doc, material),
        };
}
