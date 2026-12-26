using MaterialStudio.Files;
using MaterialStudio.Viewport;
using Rasm.Imaging.Materials;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace MaterialStudio;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialEntry(Guid Id, string Name, string Kind, string Tags, uint Hash, bool Physical, Option<MaterialFinish> Finish) {
    internal Key Key => Item.KeyOf(Id);
    internal bool Editable => Physical || Finish.IsSome;

    internal static MaterialEntry Of(RenderMaterial material)
        => new(material.Id, material.Name, material.TypeName, material.Tags, material.RenderHash,
            material.TypeId == ContentUuids.PhysicallyBasedMaterialType, material switch {
                MetalMaterial formed => formed.Binding.Read().ToOption(),
                _ => None,
            });

    internal static IO<RenderMaterial> Existing(RhinoDoc doc, Guid id)
        => Calls.Of(() => doc.RenderMaterials.Find(id)).OnMainThread;

    internal IO<Option<MaterialSample>> Read(RhinoDoc doc) => Physical switch {
        true => Existing(doc, Id).Bind(PhysicalMaterial.Read).Map(static material => Some<MaterialSample>(new MaterialSample.Physical(material))),
        false => IO.pure(Finish.Map<MaterialSample>(static finish => new MaterialSample.Formed(finish))),
    };
}

internal closed record MaterialSample {
    internal sealed record Formed(MaterialFinish Finish) : MaterialSample;
    internal sealed record Physical(PhysicalMaterial Material) : MaterialSample;

    internal string Title => this switch {
        Formed formed => MetalMaterial.Titled(formed.Finish.Design),
        Physical physical => physical.Material.Textures.Choose(static map => map.File).Head
            .Map(static file => Path.GetFileNameWithoutExtension(file.To())).IfNone("Physically Based"),
    };

    internal IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default) => this switch {
        Formed formed => MetalMaterial.Create(doc, formed.Finish, name),
        Physical physical => physical.Material.Create(doc, name || Some(Title)),
    };

    internal IO<Unit> Write(RenderMaterial material) => this switch {
        Formed formed when material is MetalMaterial held => held.Binding.Change(_ => formed.Finish).Map(unit),
        Formed => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, material.Id)),
        Physical physical => physical.Material.Apply(material).Map(unit),
    };
}

internal sealed record MaterialCatalog {
    private closed record Focus {
        internal sealed record Draft(Guid Id, MaterialSample Sample, Option<string> Name) : Focus;
        internal sealed record Stored(Guid Id) : Focus;
        internal sealed record Selection : Focus;
    }

    internal sealed record Options {
        public int Texels { get; init; } = MaterialDetail.Resting.Texels;
        public TextureProfile Profile { get; init; } = TextureProfile.Separate;
        public BakeSide Side { get; init; } = BakeSide.Front;
        public material_view_flags View { get; init; } = material_view_flags.whole;
        public Viewport.Projection Placement { get; init; }
        public bool KeepFaces { get; init; } = true;
        public bool SizeAtPick { get; init; } = true;
        public bool Measure { get; init; }
        public bool Preview { get; init; }
        public bool Original { get; init; }
        public bool SelectionOnly { get; init; }
        internal int Revision { get; init; }
    }

    private sealed record Work(Focus Focus, Options Options);

    private sealed class Session(RhinoDoc doc) {
        internal Atom<Work> State { get; } = Atom(new Work(new Focus.Selection(), new Options()));
        internal MaterialPreview Preview { get; } = new(doc);

        internal IO<Unit> Set(Focus focus)
            => Preview.Clear >> State.SwapIO(work => new Work(focus, work.Options with {
                Preview = focus is Focus.Draft,
                Original = false,
                Measure = false,
            })).Map(unit);

        internal IO<Target<MaterialCatalog>> Read
            => (from targets in Placement.Selected(doc)
                from units in DocumentUnits.Read(doc)
                from work in State.ValueIO
                let entries = toSeq(doc.RenderMaterials).Map(MaterialEntry.Of).Strict()
                let assigned = targets.Head.Bind(static target => target.Material)
                    .Filter(id => targets.ForAll(target => target.Material == Some(id))).Bind(id => entries.Find(entry => entry.Id == id))
                let edited = work.Focus switch {
                    Focus.Stored stored => entries.Find(entry => entry.Id == stored.Id),
                    Focus.Selection => assigned,
                    Focus.Draft => None,
                }
                from sample in work.Focus switch {
                    Focus.Draft draft => IO.pure(Some(draft.Sample)),
                    Focus.Stored or Focus.Selection => edited.Match(Some: entry => entry.Read(doc), None: static () => IO.pure(Option<MaterialSample>.None)),
                }
                let catalog = new MaterialCatalog(doc, units, this, work, targets, entries, assigned) {
                    Subject = edited, Loaded = sample, Sample = sample, Used = toHashSet(targets.Bind(static target => toSeq(target.Assignments.Values))),
                    Name = work.Focus switch {
                        Focus.Draft held => held.Name,
                        Focus.Stored or Focus.Selection => edited.Map(static entry => entry.Name),
                    },
                }
                select new Target<MaterialCatalog>(catalog.Identity, catalog)).OnMainThread;

        internal IO<Unit> Restore => Preview.WhileEditing(State.ValueIO.Bind(work => work.Options.Preview && !work.Options.Original
            ? Placement.Selected(doc).Bind(targets => Preview.Show(work.Focus switch {
                Focus.Draft draft => new PreviewRequest.Edited(draft.Sample, targets),
                Focus.Stored stored => Optional(doc.RenderMaterials.Find(stored.Id)).Map(MaterialEntry.Of).Filter(static entry => entry.Editable)
                    .Map<PreviewRequest>(entry => new PreviewRequest.Stored(entry, targets)),
                Focus.Selection => None,
            })).OnMainThread
            : Preview.Clear));
    }

    private MaterialCatalog(RhinoDoc document, DocumentUnits units, Session session, Work work, Seq<SurfaceTarget> targets, Seq<MaterialEntry> entries, Option<MaterialEntry> assigned)
        => (Document, Units, Current, Setup, Targets, Entries, Assigned, Focused) = (document, units, session, work.Options, targets, entries, assigned, work.Focus);

    private Session Current { get; }
    private Focus Focused { get; }
    private Option<MaterialSample> Loaded { get; init; }
    private Key Identity => Focused switch {
        Focus.Draft draft => Item.KeyOf(draft.Id),
        Focus.Stored stored => Item.KeyOf(stored.Id),
        Focus.Selection => Assigned.Map(static entry => entry.Key).IfNone(static () => new Key.Named(nameof(Selection))),
    };
    internal RhinoDoc Document { get; }
    internal DocumentUnits Units { get; }
    public Options Setup { get; init; }
    internal Seq<SurfaceTarget> Targets { get; }
    internal Seq<MaterialEntry> Entries { get; }
    internal Option<MaterialEntry> Assigned { get; }
    internal HashSet<Guid> Used { get; private init; }
    internal Option<MaterialEntry> Subject { get; private init; }
    internal Option<MaterialSample> Sample { get; init; }
    internal Option<string> Name { get; init; }
    internal string Title => (Name || Sample.Map(static sample => sample.Title)).IfNone("Material Studio");
    internal Option<MaterialFinish> Finish => Sample.Bind(static sample => sample is MaterialSample.Formed formed ? Some(formed.Finish) : None);
    internal Option<PhysicalMaterial> Physical => Sample.Bind(static sample => sample is MaterialSample.Physical physical ? Some(physical.Material) : None);
    internal bool HasMaps => Finish.IsSome || Physical.Exists(static material => !material.Textures.IsEmpty);
    internal MaterialPreview Preview => Current.Preview;
    internal IO<Unit> Restore => Current.Restore;
    internal bool Following => Focused is Focus.Selection;
    internal bool OnSelection => Subject.IsSome && Subject == Assigned;
    internal bool CanAssign => !Targets.IsEmpty && (!OnSelection || (!Setup.KeepFaces && Targets.Exists(static target => !target.Part.IsSet && target.Assignments.Count > 1)));

    private static Session Mounted(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(MaterialCatalog), _ => new Session(doc));

    internal static IO<Unit> Show(RhinoDoc doc)
        => Mounted(doc).Read.Bind(target => target.Value switch {
            { Focused: Focus.Draft } draft => MaterialsPanel.Edit(doc) >> draft.Restore,
            { Assigned: var material } catalog when material.Exists(static entry => entry.Editable) => catalog.Follow,
            { Targets.IsEmpty: true, Sample.IsSome: true } => MaterialsPanel.Edit(doc),
            _ => MaterialsPanel.Model(doc),
        });

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> view) {
        Session session = Mounted(doc);
        return session.Preview.Observe(view, session.Restore);
    }

    internal static IO<Unit> Drafted(RhinoDoc doc, Option<(Option<HashSet<Key>> Selection, MaterialCatalog Value)> draft)
        => draft.Match(
            Some: held => held.Value.TryOn,
            None: () => Mounted(doc).Restore);

    private IO<Unit> TryOn => Preview.WhileEditing(Preview.Show(Sample.Filter(_ => !Setup.Original && (Setup.Preview || (OnSelection && Sample != Loaded)))
        .Map(sample => Shared(sample).Match<PreviewRequest>(
            Some: entry => new PreviewRequest.Stored(entry, Targets),
            None: () => new PreviewRequest.Edited(sample, Targets)))));

    internal static StateSource<MaterialCatalog> Source(RhinoDoc doc) {
        Session session = Mounted(doc);
        IO<Target<MaterialCatalog>> read = session.Read;
        HostEvent<Unit> changes = HostEvent.Of(session.State).Signal() + session.Preview.Changes
            + DocumentEvents.PropertiesChanged.In(doc).Signal()
            + ContentEvent.Family.Of<ContentEvent.Renamed>().In(doc).Signal() + ContentEvent.Family.Of<ContentEvent.TextChanged>().In(doc).Signal();
        return StateSource.Keyed(read.Map(static target => Seq(target)), changes.PerTurn().Signal().Feed,
            commit => (from held in read
                       from next in IO.lift(() => commit.Selection.Filter(keys => !keys.Contains(held.Identity)).Match(
                           Some: static keys => Fault.Of(RhinoReason.Missing, keys),
                           None: () => commit.Change(held.Identity, held.Value)))
                       from saved in held.Value.Write(commit.Name, next)
                       select unit).OnMainThread);
    }

    // --- [EDITS]

    internal Fin<MaterialCatalog> Choose(Option<Key> key)
        => key.Traverse(id => Entries.Find(entry => entry.Key == id).ToFin(Fault.Of(RhinoReason.Missing, id))).As()
            .Map(entry => this with { Subject = entry });

    private IO<Unit> Write(string label, MaterialCatalog next)
        => (Subject != next.Subject) switch {
            true => next.Subject.Match(Some: entry => Stored(entry.Id), None: () => Current.Set(new Focus.Selection())),
            false => when(Setup != next.Setup, Current.State.SwapIO(work => work with { Options = next.Setup }).Map(unit)).As()
                >> when(Sample != next.Sample || Name != next.Name, next.Sample.Traverse(sample => Subject.Match(
                    Some: entry => Commits.Commit(Document, label, MaterialEntry.Existing(Document, entry.Id).Bind(material =>
                        when(Sample != next.Sample, sample.Write(material)).As()
                        >> when(Name != next.Name, next.Name.Traverse(name => Renamed(material, name)).As().Map(unit)).As())).Map(unit),
                    None: () => Current.State.SwapIO(work => work.Focus switch {
                        Focus.Draft draft => work with { Focus = draft with { Sample = sample, Name = next.Name } },
                        Focus.Selection or Focus.Stored => work,
                    }).Map(unit))).As().Map(unit)).As()
                >> when(Sample != next.Sample || Setup.Preview != next.Setup.Preview || Setup.Original != next.Setup.Original, Current.Restore).As(),
        };

    internal Fin<IO<Unit>> WithFinish(Func<MaterialFinish, IO<Unit>> run)
        => Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(Finish))).Map(run);

    internal Fin<IO<Unit>> WithSample(Func<MaterialSample, IO<Unit>> run)
        => Sample.ToFin(Fault.Of(RhinoReason.Missing, nameof(Sample))).Map(run);

    internal IO<Unit> UpdateMaps(Func<PhysicalMaterial, PhysicalMaterial> update)
        => Source(Document).Apply(new Commit<MaterialCatalog>("Set texture maps", catalog =>
            catalog.Physical.ToFin(Fault.Of(RhinoReason.Missing, nameof(PhysicalMaterial))).Map(material =>
                catalog with { Sample = new MaterialSample.Physical(update(material)) })), Some(HashSet(Identity)));

    internal IO<Unit> Draft(MaterialSample sample, Option<string> name = default)
        => IO.lift(Guid.NewGuid).Bind(id => Current.Set(new Focus.Draft(id, sample, name))) >> MaterialsPanel.Edit(Document) >> Current.Restore;

    internal IO<Unit> Follow => Current.Set(new Focus.Selection()) >> Assigned.Match(
        Some: entry => Inspect(entry),
        None: () => MaterialsPanel.Model(Document));

    internal IO<Unit> Open(MaterialEntry entry) => Stored(entry.Id) >> Inspect(entry);

    private IO<Unit> Inspect(MaterialEntry entry) => entry.Editable switch {
        true => MaterialsPanel.Edit(Document),
        false => Contents.ShowMaterials(Document, [entry.Id]),
    };

    internal IO<Unit> Rename(MaterialEntry entry, Edit<string> edit)
        => when(edit.Phase == EditPhase.Commit, MaterialEntry.Existing(Document, entry.Id)
            .Bind(material => IO.lift(edit.From(Some(material.Name))).Bind(name => Renamed(material, name)))).As();

    private static IO<Unit> Renamed(RenderMaterial material, string name)
        => Contents.Edit(material, Step.Write<RenderContent>(held => IO.lift(() =>
            held.SetName(name.Trim(), renameEvents: true, ensureNameUnique: true)))).Map(unit);

    internal IO<Unit> Refresh
        => Current.State.SwapIO(work => work with { Options = work.Options with { Revision = work.Options.Revision + 1 } }).Map(unit)
           >> Subject.Match(
               Some: entry => MaterialEntry.Existing(Document, entry.Id).Bind(material => IO.lift(Conversions.Cast<MetalMaterial>(material, entry.Id)))
                   .Bind(static material => material.Prepare().Map(unit)),
               None: static () => unitIO)
           >> Preview.Clear >> Current.Restore;

    // --- [DOCUMENT]

    internal IO<Unit> Stored(Guid id) => Current.Set(new Focus.Stored(id));

    internal Option<MaterialEntry> Shared(MaterialSample sample) => Subject.Filter(_ => Loaded == Some(sample));

    internal IO<RenderMaterial> Content(MaterialSample sample)
        => Shared(sample).Match(Some: entry => MaterialEntry.Existing(Document, entry.Id), None: () => sample.Create(Document, Name));

    internal IO<Unit> Store(MaterialSample sample, Option<ContentTarget> destination = default)
        => Contents.Pending(Content(sample))
            .Bind(material => destination.Match(
                Some: target => Contents.Assign(Document, material, target),
                None: () => Contents.Attach(Document, material)).Map(_ => material.Id))
            .Bracket().Bind(Stored).OnMainThread;

    internal IO<Unit> ApplyToLayer(MaterialSample sample)
        => Layers.Table.Current(Document).Bind(layer =>
            Store(sample, Some<ContentTarget>(new ContentTarget.Layers([new ComponentRef<Rhino.DocObjects.Layer>.ById(layer.Id)]))));

    internal IO<RenderMaterial> Baked(MaterialFinish finish)
        => MaterialBake.Of(finish.Design, MaterialDetail.Resting, Some(Document)).Bind(bake => bake.Physical(Document, finish, Name));

    internal IO<Unit> AsPhysical(MaterialEntry entry)
        => MaterialEntry.Existing(Document, entry.Id).Bind(AsPhysical);

    internal IO<Unit> AsPhysical(RenderMaterial original)
        => (from copy in Scopes.Acquired(Contents.Create(Document, new ContentSource.Physical(original)))
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(copy, original.Id))
            from physical in PhysicalMaterial.Read(material)
            from opened in Draft(new MaterialSample.Physical(physical), Conversions.Present(original.Name))
            select unit).Bracket().OnMainThread;

    internal IO<Unit> Import(Seq<FilePath> files)
        => files switch {
            [var file] when MaterialDelivery.IsSample(file) => MaterialDelivery.Open(file)
                .Bind(sample => Draft(sample, Some(Path.GetFileNameWithoutExtension(file.To())))),
            [] => unitIO,
            _ => (from materials in files.MapM(file => Contents.Pending(MaterialDelivery.IsSample(file) switch {
                true => MaterialDelivery.Open(file).Bind(sample => sample.Create(Document, Some(Path.GetFileNameWithoutExtension(file.To()))))
                    .Map(static material => (RenderContent)material),
                false => Contents.Create(Document, new ContentSource.Library(file)),
            }))
                  from added in Contents.Attach(Document, materials)
                  select materials).Bracket().Bind(materials => materials switch {
                      [RenderMaterial material] => Open(MaterialEntry.Of(material)),
                      _ => MaterialsPanel.Model(Document),
                  }).OnMainThread,
        };
}
