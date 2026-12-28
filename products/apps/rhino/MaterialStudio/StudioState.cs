using MaterialStudio.Surfaces;
using Rasm.Materials.Exchange;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialEntry(Guid Id, string Name, string Kind, string Tags, uint Hash, bool Editable, Option<MaterialFinish> Finish) {
    internal Key Key => Item.KeyOf(Id);

    internal static MaterialEntry Of(RenderMaterial material)
        => new(material.Id, material.Name, material.TypeName, material.Tags, material.RenderHash,
            material is DesignMaterial || material.TypeId == ContentUuids.PhysicallyBasedMaterialType,
            Optional(material as DesignMaterial).Bind(static design => design.Binding.Read().ToOption()));

    internal IO<RenderMaterial> Content(RhinoDoc doc) => Calls.Of(() => doc.RenderMaterials.Find(Id)).OnMainThread;
}

internal sealed record SelectedSurface(SurfaceTarget Target, HashMap<ComponentIndex, Guid> Materials, Guid Layer, string LayerName, Option<string> Block) {
    internal Option<Guid> Material => Materials.Find(Target.Face);

    internal static IO<SelectedSurface> Read(RhinoDoc doc, SurfaceTarget target)
        => from materials in target.Materials(doc)
           from owner in Calls.Of(() => doc.Objects.FindId(target.Object))
           let layer = doc.Layers[owner.Attributes.LayerIndex]
           select new SelectedSurface(target, materials, layer.Id, layer.Name,
               Optional(owner as InstanceObject).Map(static instance => instance.InstanceDefinition.Name));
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
    public Option<MaterialAppearance> Tried { get; init; }
    public bool Original { get; init; }
    public Option<Reach> Reach { get; init; }
    public bool ReplacesFaces { get; init; }
    public bool SelectionOnly { get; init; }
    public UnitsNet.Length TileWidth { get; init; } = UnitsNet.Length.FromMeters(1d);
    public TextureMappingType Shape { get; init; }
    public bool SizesAtPick { get; init; } = true;
    public Option<(MaterialTarget Target, MaterialPlacement Placement)> Pointed { get; init; }
    public int Texels { get; init; } = MaterialDetail.Resting.Texels;
    public TextureProfile Profile { get; init; } = TextureProfile.Separate;
    public BakeSide Side { get; init; } = BakeSide.Front;
    internal int Revision { get; init; }

    internal Workbench With(Subject subject) => this with { Subject = subject, Rival = None, ShowsRival = false, Tried = None, Original = false, Pointed = None };
}

internal sealed record Candidate(Option<MaterialEntry> Entry, Option<MaterialAppearance> Appearance, Option<string> Name) {
    internal string Title => (Name || Appearance.Map(static held => held.Title)).IfNone("No material");

    internal IO<MaterialAppearance> Wearable(RhinoDoc doc, Option<MaterialPlacement> placement = default)
        => Entry.Filter(_ => placement.ForAll(static place => place.Shape is TextureMappingType.None)).Match(
            Some: entry => entry.Content(doc).Map<MaterialAppearance>(static content => new StoredMaterial(content)),
            None: () => IO.lift(Appearance.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialAppearance)))));
}

internal sealed record StudioState {
    private sealed record ModelReading(DocumentUnits Units, Seq<SelectedSurface> Selected, Seq<MaterialEntry> Materials, Option<MaterialEntry> Worn);

    private sealed class Session(RhinoDoc doc) {
        private readonly Atom<(bool Watched, Option<ModelReading> Read)> _reading = Atom((Watched: false, Read: Option<ModelReading>.None));

        internal Atom<Workbench> Bench { get; } = Atom(new Workbench());
        internal Atom<Option<StudioState>> Drafting { get; } = Atom(Option<StudioState>.None);
        internal Atom<bool> Visible { get; } = Atom(value: false);

        internal HostEvent<Unit> Changes => HostEvent.Of(Bench).Signal() + Edited;

        internal IO<Unit> Watched => Edited.Within(_ => _reading.SwapIO(static held => (held.Watched, None)).Map(unit))
            >> Scopes.Acquired(_reading.SwapIO(static _ => (true, None)).Map(unit), _ => _reading.SwapIO(static _ => (false, None)).Map(unit));

        private HostEvent<Unit> Edited => DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.AttributesChanged.In(doc).Signal() + DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.UnitsChanged.In(doc).Signal()
            + DocumentEvents.MappingChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal() + DocumentEvents.ObjectMappingChanged.In(doc).Signal()
            + DocumentEvents.ObjectReplaced.In(doc).Signal() + DocumentEvents.ObjectDeleted.In(doc).Signal()
            + DocumentEvents.ContentsChanged.In(doc).Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, unit))
            + ContentEvent.Family.Of<ContentEvent.Associated>().In(doc).Choose(static change => change switch {
                ContentEvent.Added { Content: var content } => Conversions.Present(content is RenderMaterial, unit),
                ContentEvent.Changed { Content: var content } => Conversions.Present((content.TopLevelParent ?? content) is RenderMaterial { DocumentOwner: not null }, unit),
                ContentEvent.Removed or ContentEvent.Renamed or ContentEvent.Replaced or ContentEvent.TextChanged => Some(unit),
                ContentEvent.BlossomBegan or ContentEvent.BlossomEnded or ContentEvent.GroupChanged or ContentEvent.Removing or ContentEvent.Replacing => None,
            })
            + DocumentEvents.UndoRedone.In(doc).Choose(static args => Conversions.Present(args.IsEndUndo || args.IsEndRedo, unit));

        internal IO<StudioState> Read
            => (from model in _reading.ValueIO.Bind(held => held.Read.Match(Some: IO.pure, None: () => Fresh))
                from bench in Bench.ValueIO
                from held in Resolved(bench.Subject, model)
                from rival in bench.Rival.Traverse(subject => Resolved(subject, model)).As()
                select new StudioState(doc, this, model, held) { Bench = bench, Rival = rival, Appearance = held.Appearance, Name = held.Name }).OnMainThread;

        private IO<ModelReading> Fresh
            => from targets in SurfaceTarget.Selected(doc)
               from selected in targets.MapM(target => SelectedSurface.Read(doc, target))
               from units in DocumentUnits.Read(doc)
               let materials = toSeq(doc.RenderMaterials).Map(MaterialEntry.Of).Strict()
               let worn = selected.Head.Bind(static row => row.Material).Filter(id => selected.ForAll(row => row.Material == Some(id)))
                   .Bind(id => materials.Find(entry => entry.Id == id))
               let read = new ModelReading(units, selected, materials, worn)
               from kept in _reading.SwapIO(held => (held.Watched, Some(read).Filter(_ => held.Watched)))
               select read;

        private IO<Candidate> Resolved(Subject subject, ModelReading model)
            => subject switch {
                Subject.Draft draft => IO.pure(new Candidate(None, Some(draft.Appearance), draft.Name)),
                Subject.Stored { Id: var id } => Stored(model.Materials.Find(entry => entry.Id == id)),
                Subject.Selection => Stored(model.Worn),
            };

        private IO<Candidate> Stored(Option<MaterialEntry> found)
            => found.Traverse(entry => entry.Content(doc).Bind(MaterialAppearance.Read)).As()
                .Map(appearance => new Candidate(found, appearance, found.Map(static entry => entry.Name)));
    }

    private StudioState(RhinoDoc document, Session session, ModelReading model, Candidate held)
        => (Document, Current, Units, Selected, Materials, Worn, Held) = (document, session, model.Units, model.Selected, model.Materials, model.Worn, held);

    private Session Current { get; }
    internal RhinoDoc Document { get; }
    internal DocumentUnits Units { get; }
    internal Seq<SelectedSurface> Selected { get; }
    internal Seq<MaterialEntry> Materials { get; }
    internal Option<MaterialEntry> Worn { get; }
    internal Candidate Held { get; }
    internal Option<Candidate> Rival { get; private init; }
    public Workbench Bench { get; init; } = new();
    internal Option<MaterialAppearance> Appearance { get; init; }
    internal Option<string> Name { get; init; }

    internal Option<MaterialEntry> Stored => Held.Entry;
    internal Option<MaterialFinish> Finish => Appearance.Bind(static held => Optional(held as MaterialFinish));
    internal Option<PhysicalMaterial> Physical => Appearance.Bind(static held => Optional(held as PhysicalMaterial));
    internal string Title => (Held with { Name = Name, Appearance = Appearance }).Title;
    internal bool IsDraft => Bench.Subject is Subject.Draft;
    internal bool IsWorn => Stored.IsSome && Stored.Map(static entry => entry.Id) == Worn.Map(static entry => entry.Id);
    internal bool HasMaps => Finish.IsSome || Physical.Exists(static held => !held.Textures.IsEmpty);
    internal HashSet<Guid> Wearing => toHashSet(Selected.Bind(static row => toSeq(row.Materials.Values)));
    internal Reach Reach => (Bench.Reach.Filter(held => held.Target(this).IsSome) || Reach.Offered(this).Head).IfNone(Reach.Objects);

    // --- [SESSIONS]

    private static Session Mounted(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(StudioState), _ => new Session(doc));

    internal static IO<StudioState> Read(RhinoDoc doc) => Mounted(doc).Read;

    internal static IO<bool> Visible(RhinoDoc doc) => Mounted(doc).Visible.ValueIO;

    private Key Identity => Bench.Subject switch {
        Subject.Draft { Id: var id } => Item.KeyOf(id),
        Subject.Stored { Id: var id } => Item.KeyOf(id),
        Subject.Selection => Worn.Map(static entry => entry.Key).IfNone(static () => new Key.Named(nameof(Subject.Selection))),
    };

    internal static StateSource<StudioState> Source(RhinoDoc doc) {
        Session session = Mounted(doc);
        IO<Target<StudioState>> read = session.Read.Map(static state => new Target<StudioState>(state.Identity, state));
        return StateSource.Keyed(read.Map(static target => Seq(target)), session.Changes.PerTurn().Signal().Feed,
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
        return from watched in session.Watched
               from preview in MaterialPreview.Open(doc)
               let shown = from visible in view.Read.Bind(held => session.Visible.SwapIO(_ => held.Exists(static panel => !panel.Hidden)))
                           from held in session.Drafting.ValueIO
                           from state in held.Match(Some: IO.pure, None: () => session.Read)
                           from drawn in state.Previewed.Filter(_ => visible).Match(
                               Some: next => preview.Show(next.Appearance, next.Target, next.Placement),
                               None: () => preview.Clear)
                           select unit
               from followed in (session.Changes + HostEvent.Of(session.Drafting).Signal() + HostEvent.Of(view.Changed).Signal()).PerTurn().Within(_ => shown)
               from opened in shown
               from closed in Scopes.Released(session.Visible.SwapIO(static _ => false).Map(unit))
               select unit;
    }

    // --- [PREVIEW]

    internal Option<(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement)> Previewed
        => from appearance in Bench.Original ? None
                : Bench.Tried || Rival.Filter(_ => Bench.ShowsRival).Bind(static other => other.Appearance) || Appearance.Filter(_ => Differs || Bench.Pointed.IsSome)
           from target in Bench.Pointed.Map(static at => at.Target) || Showing
           select (appearance, target, Bench.Pointed.Map(static at => at.Placement));

    internal bool Differs => Appearance.IsSome && (IsDraft || Appearance != Held.Appearance || (Stored.IsSome && !IsWorn && !Selected.IsEmpty));

    private Option<MaterialTarget> Showing
        => (Bench.Tried.IsNone && !Bench.ShowsRival && IsWorn, Selected) switch {
            (false, { IsEmpty: false }) => Reach.Target(this),
            _ => (Stored || Worn).Map<MaterialTarget>(static entry => new MaterialTarget.Uses(entry.Id)),
        };

    // --- [EDITS]

    internal static IO<Unit> Bring(RhinoDoc doc, Func<Workbench, Workbench> change) => Mounted(doc).Bench.SwapIO(change).Map(unit);

    internal IO<Unit> Bring(Func<Workbench, Workbench> change) => Bring(Document, change);

    internal StudioState With(MaterialAppearance appearance) => this with { Appearance = Some(appearance) };

    private IO<Unit> Write(string label, StudioState next)
        => when(Bench != next.Bench, Bring(_ => next.Bench)).As()
            >> when(Appearance != next.Appearance || Name != next.Name, next.Appearance.Traverse(appearance => Stored.Match(
                Some: entry => Commits.Commit(Document, label, entry.Content(Document).Bind(content =>
                    when(Appearance != next.Appearance, appearance.Write(content)).As()
                    >> when(Name != next.Name, next.Name.Traverse(name => Renamed(content, name)).As().Map(unit)).As())).Map(unit),
                None: () => UndoRecords.Write(Document, label, Current.Bench.ValueIO.Map(static bench => bench.Subject),
                    subject => Bring(bench => bench with { Subject = subject }),
                    Bench.Subject is Subject.Draft draft ? draft with { Appearance = appearance, Name = next.Name } : next.Bench.Subject))).As().Map(unit)).As();

    internal static IO<Unit> Renamed(RenderMaterial content, string name)
        => Contents.Edit(content, Step.Write<RenderContent>(held => IO.lift(() =>
            held.SetName(name.Trim(), renameEvents: true, ensureNameUnique: true)))).Map(unit);

    internal static IO<Unit> Draft(RhinoDoc doc, MaterialAppearance appearance, Option<string> name = default)
        => IO.lift(Guid.NewGuid).Bind(id => Bring(doc, bench => bench.With(new Subject.Draft(id, appearance, name)))) >> StudioPanel.Open(doc, StudioTools.Edit);

    internal static IO<Unit> Open(RhinoDoc doc, Guid material)
        => Bring(doc, bench => bench.With(new Subject.Stored(material))) >> StudioPanel.Open(doc, StudioTools.Edit);

    internal IO<Unit> Follow => Bring(static bench => bench.With(new Subject.Selection()));

    // --- [DOCUMENT]

    internal IO<Unit> Assign(MaterialTarget target, Option<MaterialPlacement> placement = default) => Assign(Held, target, placement);

    internal Fin<IO<Unit>> Applied => Reach.Target(this).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))).Map(target => Assign(target));

    internal IO<Unit> Assign(Candidate candidate, MaterialTarget target, Option<MaterialPlacement> placement = default)
        => from appearance in candidate.Wearable(Document, placement)
           from material in target.Assign(Document, appearance, placement, candidate.Name)
           from opened in Bring(bench => bench.With(new Subject.Stored(material.Id)))
           select unit;

    internal IO<Unit> Try(Option<MaterialAppearance> appearance) => Bring(bench => bench with { Tried = appearance });

    internal IO<Unit> Keep
        => from appearance in Held.Wearable(Document)
           from material in Contents.Pending(appearance.Create(Document, Name)).Bind(content => Contents.Attach(Document, content).Map(_ => content.Id)).Bracket()
           from opened in Bring(bench => bench.With(new Subject.Stored(material)))
           select unit;

    internal IO<Unit> Refresh
        => Bring(static bench => bench with { Revision = bench.Revision + 1 }) >> Stored.Traverse(entry => entry.Content(Document)
            .Bind(content => IO.lift(Conversions.Cast<DesignMaterial>(content, entry.Id))).Bind(static material => material.Prepare())).As().Map(unit);

    internal IO<Unit> Mapped(Func<PhysicalMaterial, PhysicalMaterial> change)
        => Source(Document).Apply(new Commit<StudioState>("Set texture maps", state =>
            state.Physical.ToFin(Fault.Of(RhinoReason.Missing, nameof(PhysicalMaterial))).Map(held => state.With(change(held)))), Some(HashSet(Identity)));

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
