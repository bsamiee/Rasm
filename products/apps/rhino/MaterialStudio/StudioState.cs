using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Repairs;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Viewport;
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

    internal Key Key => Item.KeyOf(Id);

    internal static MaterialEntry Of(RenderMaterial material)
        => new(material.Id, material.Name, material.TypeName, material.Tags, material.RenderHash,
            material is DesignMaterial || material.TypeId == ContentUuids.PhysicallyBasedMaterialType,
            Optional(material as DesignMaterial).Bind(static design => design.Binding.Read().ToOption())) { IsShared = material is not FormedMaterial { Source.IsSome: true } };

    internal IO<RenderMaterial> Content(RhinoDoc doc) => Calls.Of(() => doc.RenderMaterials.Find(Id)).OnMainThread;
}

internal sealed record SelectedSurface(
    SurfaceTarget Target, HashMap<ComponentIndex, Guid> Materials, BoundingBox Bounds, Guid Layer, string LayerName, Option<string> Block) {
    internal Option<Guid> Material => Materials.Find(Target.Face);
    internal bool IsFormed { get; private init; }
    internal uint Revision { get; private init; }

    internal static IO<SelectedSurface> Read(RhinoDoc doc, SurfaceTarget target)
        => (from materials in target.Materials(doc)
            from owner in Calls.Of(() => doc.Objects.FindId(target.Object))
            from face in use(() => target.Face.IsSet ? new ObjRef(doc, target.Object, target.Face) : new ObjRef(doc, target.Object))
            let layer = doc.Layers[owner.Attributes.LayerIndex]
            let whole = owner.Geometry.GetBoundingBox(accurate: false)
            let bounds = Optional(face.Geometry()).Filter(_ => target.Face.IsSet).Map(static part => part.GetBoundingBox(accurate: false))
                .Filter(static box => box.IsValid).IfNone(whole)
            let formed = toHashMap(toSeq(materials.AsIterable()).Choose(row => Optional(doc.RenderMaterials.Find(row.Value) as FormedMaterial).Map(held => (row.Key, held))))
            select new SelectedSurface(target, materials.Map((face, id) => formed.Find(face).Bind(static held => held.Source).Map(static design => design.Id).IfNone(id)), bounds, layer.Id, layer.Name,
                Optional(owner as InstanceObject).Map(static instance => instance.InstanceDefinition.Name)) { IsFormed = formed.ContainsKey(target.Face), Revision = owner.RuntimeSerialNumber }).Bracket();
}

internal closed record Subject {
    internal sealed record Selection : Subject;
    internal sealed record Stored(Guid Id) : Subject;
    internal sealed record Draft(Guid Id, MaterialAppearance Appearance, Option<string> Name) : Subject;
}

internal sealed record Workbench {
    public Subject Subject { get; init; } = new Subject.Selection();
    public Option<Subject> Rival { get; init; }
    public bool ShowsRival { get; init; }
    public Option<Subject> Tried { get; init; }
    public Option<Subject> Hovered { get; init; }
    public Option<MaterialTarget> Beside { get; init; }
    public Option<ViewLine> Split { get; init; }
    public bool Original { get; init; }
    public Option<Reach> Reach { get; init; }
    public bool ReplacesFaces { get; init; }
    public GalleryPosition Gallery { get; init; } = new();
    public TextureMappingType Shape { get; init; }
    public bool SizesAtPick { get; init; } = true;
    public Option<(MaterialTarget Target, MaterialPlacement Placement)> Pointed { get; init; }
    public Option<(Reach Reach, MaterialTarget Target)> Carried { get; init; }
    public Option<SettingOut> SettingOut { get; init; }
    public bool Guided { get; init; }
    public Option<WallMeasure> Colored { get; init; }
    public Repairing Repair { get; init; } = new();
    public Option<PickedUnit> Picked { get; init; }
    public Option<CellPen<string>> Pen { get; init; }
    public Laying Laying { get; init; } = new();
    public HashSet<Key> Locked { get; init; } = [];
    public Option<LotColors> Colors { get; init; }
    public Option<WallOrder> Order { get; init; }
    public PackOrder Packs { get; init; } = new();
    public DeliverySettings Delivery { get; init; } = new();
    public bool CutsAlone { get; init; } = true;
    internal int Revision { get; init; }

    internal Workbench With(Subject subject) => this with { Subject = subject, Rival = None, ShowsRival = false, Beside = None, Split = None, Tried = None, Hovered = None, Original = false, Pointed = None, Carried = None, Colors = None, Repair = Repair with { Chosen = None }, Picked = None, Pen = None, Laying = Laying.Rested() };
}

internal sealed record Candidate(Option<MaterialEntry> Entry, Option<MaterialAppearance> Appearance, Option<string> Name) {
    internal string Title => (Name || Appearance.Map(static held => held.Title)).IfNone("No material");

    internal IO<MaterialAppearance> Wearable(RhinoDoc doc, Option<MaterialPlacement> placement = default)
        => Entry.Filter(_ => placement.ForAll(static place => place.Shape is TextureMappingType.None || place.Channel.IsSome)).Match(
            Some: entry => entry.Content(doc).Map<MaterialAppearance>(static content => new StoredMaterial(content)),
            None: () => IO.lift(Appearance.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialAppearance)))));
}

internal sealed record StudioState {
    private sealed record ModelReading(DocumentUnits Units, Seq<SelectedSurface> Selected, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Laid, Seq<MaterialEntry> Materials, Option<MaterialEntry> Worn);

    private sealed class Session(RhinoDoc doc) {
        private sealed record Kept(bool Watched, Option<(DocumentUnits Units, Seq<SelectedSurface> Selected, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Laid)> Scene = default, HashMap<MaterialTarget, Seq<ReachedSurface>> Reached = default);

        private static readonly ReadModel<ContentRows<MaterialEntry>> s_materials = ContentRows.Of<RenderMaterial, MaterialEntry>(MaterialEntry.Of);

        private readonly Atom<Kept> _kept = Atom(new Kept(Watched: false));

        internal Atom<Workbench> Bench { get; } = Atom(new Workbench());
        internal Atom<Option<StudioState>> Drafting { get; } = Atom(Option<StudioState>.None);
        internal Atom<bool> Visible { get; } = Atom(value: false);
        internal Atom<ViewLine> Line { get; } = Atom(ViewLine.Middle);

        internal HostEvent<Unit> Changes => HostEvent.Of(Bench).Signal() + Edited + MaterialGallery.Changed(doc) + Building.Changed(doc)
            + s_materials.Changed(doc).Signal() + Viewports.ModeSwitched.In(doc).Signal()
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler).Signal();

        internal IO<Unit> Watched => Edited.Within(_ => _kept.SwapIO(static held => new Kept(held.Watched)).Map(unit))
            >> Scopes.Acquired(_kept.SwapIO(static _ => new Kept(Watched: true)).Map(unit), _ => _kept.SwapIO(static _ => new Kept(Watched: false)).Map(unit));

        private HostEvent<Unit> Edited => DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.AttributesChanged.In(doc).Signal() + DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.UnitsChanged.In(doc).Signal()
            + DocumentEvents.MappingChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal() + DocumentEvents.ObjectMappingChanged.In(doc).Signal()
            + DocumentEvents.ObjectReplaced.In(doc).Signal() + DocumentEvents.ObjectDeleted.In(doc).Signal()
            + DocumentEvents.ContentsChanged.In(doc).Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, unit))
            + DocumentEvents.UndoRedone.In(doc).Choose(static change => Conversions.Present(change.Stepped, unit));

        internal IO<StudioState> Read
            => (from model in Model
                from bench in Bench.ValueIO
                from held in Resolved(bench.Subject, model)
                from rival in bench.Rival.Traverse(subject => Resolved(subject, model)).As()
                from tried in (bench.Hovered || bench.Tried).Traverse(subject => Resolved(subject, model)).As()
                from gallery in MaterialGallery.Read(doc)
                from measured in Building.Read(doc)
                from realtime in IO.lift(() => doc.Views.ActiveView?.RealtimeDisplayMode is not null)
                let state = new StudioState(doc, this, model, held) {
                    Bench = bench, Rival = rival, Tried = tried, Gallery = gallery, Measured = measured, Realtime = realtime, Appearance = held.Appearance, Name = held.Name,
                }
                from reached in Conversions.Present(state.Differs, state).Bind(static shown => shown.Bench.Carried.Map(static over => over.Target)
                    || shown.Bench.SettingOut.Bind(static held => held.Walls()) || shown.Reach.Target(shown)).Match(
                    Some: Reached, None: static () => IO.pure(Seq<ReachedSurface>()))
                from painted in RepairBrush.Read(state, Reached)
                select state with { Reached = reached, Painted = painted }).OnMainThread;

        private IO<Seq<ReachedSurface>> Reached(MaterialTarget target)
            => _kept.ValueIO.Bind(held => held.Reached.Find(target).Match(
                Some: IO.pure,
                None: () => from rows in target.Reached(doc)
                            from kept in _kept.SwapIO(now => now.Watched ? now with { Reached = now.Reached.AddOrUpdate(target, rows) } : now)
                            select rows));

        private IO<ModelReading> Model
            => from scene in _kept.ValueIO.Bind(held => held.Scene.Match(Some: IO.pure, None: () => Fresh))
               from stored in s_materials.State(doc).Read
               let worn = scene.Selected.Head.Bind(static row => row.Material).Filter(id => scene.Selected.ForAll(row => row.Material == Some(id))).Bind(stored.Find)
               select new ModelReading(scene.Units, scene.Selected, scene.Laid, stored.Rows.Filter(static entry => entry.IsShared).Strict(), worn);

        private IO<(DocumentUnits Units, Seq<SelectedSurface> Selected, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Laid)> Fresh
            => from targets in SurfaceTarget.Selected(doc)
               from selected in targets.MapM(target => SelectedSurface.Read(doc, target))
               from units in DocumentUnits.Read(doc)
               from laid in new MaterialTarget.Surfaces(targets).Reached(doc).Bind(static reached => MaterialOverrides.Read(reached.Map(static row => row.Placed).Strict()))
               let read = (Units: units, Selected: selected, Laid: laid)
               from kept in _kept.SwapIO(held => held.Watched ? held with { Scene = Some(read) } : held)
               select read;

        private IO<Candidate> Resolved(Subject subject, ModelReading model)
            => subject switch {
                Subject.Draft draft => IO.pure(new Candidate(None, Some(draft.Appearance), draft.Name)),
                Subject.Stored { Id: var id } => Stored(model.Materials.Find(entry => entry.Id == id)),
                Subject.Selection => Stored(model.Worn),
            };

        private IO<Candidate> Stored(Option<MaterialEntry> found)
            => found.Traverse(entry => from content in entry.Content(doc)
                                       from uses in Contents.Uses(doc, entry.Id)
                                       from appearance in MaterialAppearance.Read(content)
                                       select (Entry: entry with { Uses = uses, IsCurrent = content is not DesignMaterial { IsFormed: false } }, Appearance: appearance)).As()
                .Map(static held => new Candidate(held.Map(static row => row.Entry), held.Map(static row => row.Appearance), held.Map(static row => row.Entry.Name)));
    }

    private StudioState(RhinoDoc document, Session session, ModelReading model, Candidate held)
        => (Document, Current, Units, Selected, Laid, Materials, Worn, Held) = (document, session, model.Units, model.Selected, model.Laid, model.Materials, model.Worn, held);

    private Session Current { get; }
    internal RhinoDoc Document { get; }
    internal DocumentUnits Units { get; }
    internal Seq<SelectedSurface> Selected { get; }
    internal Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Laid { get; init; }
    internal Seq<MaterialEntry> Materials { get; }
    internal Option<MaterialEntry> Worn { get; }
    internal Candidate Held { get; }
    internal Option<Candidate> Rival { get; private init; }
    internal Option<Candidate> Tried { get; private init; }
    internal GalleryContents Gallery { get; private init; } = GalleryContents.Empty;
    internal BuildingReading Measured { get; private init; } = BuildingReading.Empty;
    internal Seq<ReachedSurface> Reached { get; private init; }
    internal Seq<(PlacedObject Placed, MaterialOverrides Overrides)> Painted { get; init; }
    internal bool Realtime { get; private init; }
    public Workbench Bench { get; init; } = new();
    internal Option<MaterialAppearance> Appearance { get; init; }
    internal Option<string> Name { get; init; }

    internal Option<MaterialEntry> Stored => Held.Entry;
    internal Option<MaterialFinish> Finish => Appearance.Bind(static held => Optional(held as MaterialFinish));
    internal Option<PhysicalMaterial> Physical => Appearance.Bind(static held => Optional(held as PhysicalMaterial));
    private Option<Candidate> InPlace => Tried || Rival.Filter(_ => Bench.ShowsRival && Bench.Beside.IsNone && Bench.Split.IsNone);
    internal Candidate Shown => InPlace.IfNone(Held with { Name = Name, Appearance = Appearance });
    internal string Title => (Held with { Name = Name, Appearance = Appearance }).Title;
    internal bool IsDraft => Bench.Subject is Subject.Draft;
    private bool IsWorn => Shown.Entry.IsSome && Shown.Entry.Map(static entry => entry.Id) == Worn.Map(static entry => entry.Id);
    internal bool HasMaps => Finish.IsSome || Physical.Exists(static held => !held.Textures.IsEmpty);
    internal bool AwaitsForming => DesignMaterial.Forming.IsFail && !Shown.Entry.Exists(static entry => entry.IsCurrent);
    internal HashSet<Guid> Wearing => toHashSet(Selected.Bind(static row => toSeq(row.Materials.Values)));
    internal Reach Reach => (Bench.Carried.Map(static over => over.Reach) || Bench.Reach.Filter(held => held.Target(this).IsSome) || Reach.Offered(this).Head).IfNone(Reach.Objects);

    internal static StateScope<StudioState, MaterialDesign> Designed { get; } = new(static state => state.Finish.Map(static finish => finish.Design)) {
        Write = Some<Func<StudioState, MaterialDesign, Fin<StudioState>>>(static (state, design) =>
            state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(finish => state.With(finish with { Design = design }))),
    };

    // --- [SESSIONS]

    private static Session Mounted(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(StudioState), _ => new Session(doc));

    internal static IO<StudioState> Read(RhinoDoc doc) => Mounted(doc).Read;

    internal static IO<bool> Visible(RhinoDoc doc) => Mounted(doc).Visible.ValueIO;

    internal Key Identity => Bench.Subject switch {
        Subject.Draft { Id: var id } => Item.KeyOf(id),
        Subject.Stored { Id: var id } => Item.KeyOf(id),
        Subject.Selection => Worn.Map(static entry => entry.Key).IfNone(static () => new Key.Named(nameof(Subject.Selection))),
    };

    internal static StateSource<StudioState> Source(RhinoDoc doc) {
        Session session = Mounted(doc);
        IO<Target<StudioState>> read = session.Read.Map(static state => new Target<StudioState>(state.Identity, state));
        return new(read.Map(static target => Seq(target)), session.Changes.PerTurn().Signal().Feed,
            commit => (from held in read
                       from next in IO.lift(() => commit.Selection.Filter(keys => !keys.Contains(held.Identity)).Match(
                           Some: static keys => Fault.Of(RhinoReason.Missing, keys),
                           None: () => commit.Change(held.Identity, held.Value)))
                       from saved in held.Value.Write(commit.Name, next)
                       select unit).OnMainThread);
    }

    internal static IO<Unit> Drafted(RhinoDoc doc, Option<(Option<HashSet<Key>> Selection, StudioState Value)> draft)
        => Mounted(doc).Drafting.SwapIO(_ => draft.Map(static held => held.Value)).Map(unit);

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> view) {
        Session session = Mounted(doc);
        Option<Func<RhinoDoc, IO<ISurfacePainter>>> painter = DesignMaterial.Forming.ToOption().Map<Func<RhinoDoc, IO<ISurfacePainter>>>(static forming => forming.Painter);
        return from watched in session.Watched
               from shownFirst in MaterialPreview.Open(doc, painter)
               from shownBeside in MaterialPreview.Open(doc, painter)
               from gallery in MaterialGallery.Follow(doc,
                   HostEvent.Of(session.Bench).Choose(static bench => Some(bench.Gallery)).Distinct(static _ => unit, static place => place))
               from guided in Building.Follow(doc)
               let shown = from visible in view.Read.Bind(held => session.Visible.SwapIO(_ => held.Exists(static panel => !panel.Hidden)))
                           from held in session.Drafting.ValueIO
                           from state in held.Match(Some: IO.pure, None: () => session.Read)
                           from asked in when(visible && (!state.Bench.Guided || !state.Selected.IsEmpty),
                               Building.Ask(doc, state.Bench.Guided ? state.Selected.Map(static row => row.Target).Strict() : [])).As()
                           from colored in Building.Show(doc, state.Bench.Colored.Filter(_ => visible && state.Bench.Guided))
                           from moved in state.Bench.Split.Traverse(split => session.Line.SwapMaybeIO(line => Conversions.Present(line != split, split))).As()
                           from picked in view.Read.Bind(panel => RepairBrush.Show(doc,
                               panel.Exists(static open => !open.Hidden && open.Panel != PanelState.Closed && open.Tool == StudioTools.Paint), state.Painted))
                           from drawn in Seq((Preview: shownFirst, Worn: state.OnReach, Side: state.Side(rival: false)), (Preview: shownBeside, Worn: state.OnOther, Side: state.Side(rival: true)))
                               .Map(half => half.Worn.Filter(_ => visible && !state.Bench.Original).Match(
                                   Some: next => half.Preview.Show(next.Appearance, next.Target, next.Placement, half.Side),
                                   None: () => half.Preview.Clear)).IterM(identity)
                           select unit
               from followed in (session.Changes + HostEvent.Of(session.Drafting).Signal() + HostEvent.Of(view.Changed).Signal()).PerTurn().Within(_ => shown)
               from opened in shown
               from closed in Scopes.Released(session.Visible.SwapIO(static _ => false).Map(unit) >> RepairBrush.Show(doc, open: false, []))
               select unit;
    }

    // --- [PREVIEW]

    internal Seq<(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement)> Previewed
        => Bench.Original ? [] : OnReach.ToSeq() + OnOther.ToSeq();

    private Option<(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement)> OnReach
        => from appearance in Shown.Appearance.Filter(_ => Differs || Bench.Pointed.IsSome)
           from row in Bench.Carried.Map(over => (Appearance: appearance, over.Target, Placement: Option<MaterialPlacement>.None))
               || Bench.Pointed.Map(at => (Appearance: appearance, at.Target, Placement: Some(at.Placement)))
               || Bench.SettingOut.Bind(held => held.Walls(Bench.Beside).Map(target => held.On(appearance, target)))
               || Showing.Map(target => (Appearance: appearance, Target: target, Placement: Option<MaterialPlacement>.None))
           select row;

    private Option<(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement)> OnOther
        => from wall in Bench.Beside || Bench.Split.Bind(_ => Bench.SettingOut.Bind(static held => held.Walls()) || Showing)
           from other in Rival
           from appearance in other.Appearance
           select Bench.SettingOut.Map(held => held.On(appearance, wall)).IfNone((appearance, wall, Option<MaterialPlacement>.None));

    private Option<(Atom<ViewLine> Line, bool Opposite)> Side(bool rival)
        => Bench.Split.Filter(_ => Rival.IsSome).Map(_ => (Current.Line, rival == Bench.ShowsRival));

    internal bool Differs => Shown.Appearance.IsSome && (Bench.SettingOut.IsSome || Bench.Carried.IsSome, InPlace.IsSome, Shown.Entry.IsSome) switch {
        (true, _, _) or (_, _, false) => true,
        (false, true, true) => !IsWorn,
        (false, false, true) => Appearance != Held.Appearance || (!IsWorn && !Selected.IsEmpty),
    };

    private Option<MaterialTarget> Showing
        => (InPlace.IsNone && IsWorn, Selected) switch {
            (false, { IsEmpty: false }) => Reach.Target(this),
            _ => (Stored || Worn).Map<MaterialTarget>(static entry => new MaterialTarget.Uses(entry.Id)),
        };

    // --- [EDITS]

    internal static IO<Unit> Bring(RhinoDoc doc, Func<Workbench, Workbench> change) => Mounted(doc).Bench.SwapIO(change).Map(unit);

    internal IO<Unit> Bring(Func<Workbench, Workbench> change) => Bring(Document, change);

    private static IO<Unit> Take(RhinoDoc doc, string label, Subject next)
        => from bench in Mounted(doc).Bench.ValueIO
           from recorded in IO.lift(() => bench.Subject is Subject.Draft || doc.UndoRecordingIsActive).OnMainThread
           from taken in recorded switch {
               true => UndoRecords.Write(doc, label, IO.pure(bench.Subject), subject => Bring(doc, held => held.With(subject)), next),
               false => Bring(doc, held => held.With(next)),
           }
           select unit;

    internal StudioState With(MaterialAppearance appearance) => this with { Appearance = Some(appearance) };

    private IO<Unit> Write(string label, StudioState next) {
        IO<Unit> written = when(Bench.Subject != next.Bench.Subject, Take(Document, label, next.Bench.Subject)).As()
            >> when(Bench != next.Bench, Bring(_ => next.Bench)).As()
            >> when(Laid != next.Laid, Laying.Write(this, label, next.Laid)).As()
            >> when(Appearance != next.Appearance || Name != next.Name, next.Appearance.Traverse(appearance => Stored.Match(
                Some: entry => Commits.Commit(Document, label, entry.Content(Document).Bind(content =>
                    when(Appearance != next.Appearance, appearance.Write(content)).As()
                    >> when(Name != next.Name, next.Name.Traverse(name => Renamed(content, name)).As().Map(unit)).As())).Map(unit),
                None: () => UndoRecords.Write(Document, label, Current.Bench.ValueIO.Map(static bench => bench.Subject),
                    subject => Bring(bench => bench with { Subject = subject }),
                    Bench.Subject is Subject.Draft draft ? draft with { Appearance = appearance, Name = next.Name } : next.Bench.Subject))).As().Map(unit)).As();
        return Painted == next.Painted ? written : RepairBrush.Write(this, label, next.Painted, written);
    }

    internal static IO<Unit> Renamed(RenderMaterial content, string name)
        => Contents.Edit(content, Step.Write<RenderContent>(held => IO.lift(() =>
            held.SetName(name.Trim(), renameEvents: true, ensureNameUnique: true)))).Map(unit);

    internal static IO<Unit> Draft(RhinoDoc doc, MaterialAppearance appearance, Option<string> name = default)
        => IO.lift(Guid.NewGuid).Bind(id => Take(doc, $"Open {name.IfNone(appearance.Title)}", new Subject.Draft(id, appearance, name))) >> StudioPanel.Open(doc, StudioTools.Edit);

    internal static IO<Unit> Open(RhinoDoc doc, Guid material)
        => Take(doc, "Open Material", new Subject.Stored(material)) >> StudioPanel.Open(doc, StudioTools.Edit);

    internal IO<Unit> Follow => Take(Document, "Follow the Selection", new Subject.Selection());

    // --- [DOCUMENT]

    internal IO<Unit> Assign(MaterialTarget target, Option<MaterialPlacement> placement = default) => Assign(Shown, target, placement);

    internal Fin<IO<Unit>> Applied => Bench.SettingOut.IsSome ? Placement.Accepted(this)
        : Reach.Target(this).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))).Map(target => Assign(target));

    internal IO<Unit> Assign(Candidate candidate, MaterialTarget target, Option<MaterialPlacement> placement = default)
        => candidate.Wearable(Document, placement).Bind(appearance => Commits.Commit(Document, candidate.Title,
            target.Assign(Document, appearance, placement, candidate.Name).Bind(material => Take(Document, candidate.Title, new Subject.Stored(material.Id)))));

    internal IO<Unit> Try(Option<Subject> subject) => Bring(bench => bench with { Tried = subject });

    internal IO<Unit> Keep
        => (from appearance in Held.Wearable(Document)
            from material in Contents.Pending(appearance.Create(Document, Name))
            from added in Commits.Commit(Document, $"Add {Title}", Contents.Attach(Document, material) >> Take(Document, Title, new Subject.Stored(material.Id)))
            select unit).Bracket().OnMainThread;

    internal IO<Unit> Refresh
        => Bring(static bench => bench with { Revision = bench.Revision + 1 }) >> Stored.Traverse(entry => entry.Content(Document)
            .Bind(content => IO.lift(Conversions.Cast<DesignMaterial>(content, entry.Id))).Bind(static material => material.Prepare())).As().Map(unit);

    internal IO<Unit> Mapped(Func<PhysicalMaterial, PhysicalMaterial> change)
        => Source(Document).Write(new Commit<StudioState>("Set texture maps", state =>
            state.Physical.ToFin(Fault.Of(RhinoReason.Missing, nameof(PhysicalMaterial))).Map(held => state.With(change(held)))) { Selection = Some(HashSet(Identity)) });

    internal static IO<Unit> Copied(RhinoDoc doc, RenderMaterial original)
        => (from copy in Scopes.Acquired(Contents.Create(doc, new ContentSource.Physical(original)))
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(copy, original.Id))
            from physical in PhysicalMaterial.Read(material)
            from opened in Draft(doc, physical, Conversions.Present(original.Name))
            select unit).Bracket().OnMainThread;

    internal static IO<Unit> Picked(RhinoDoc doc, RenderMaterial material)
        => MaterialEntry.Of(material) switch {
            { Editable: true } entry => Open(doc, entry.Id),
            _ => Copied(doc, material),
        };
}
