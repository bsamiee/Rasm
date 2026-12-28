using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Arches.Placement;
using Arches.Viewport.Controls;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rhino;
using Rhino.DocObjects;

namespace Arches.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ProfileMenu(ArchFamily Family, Option<Guid> Viewport = default, int Row = 0);

internal sealed record ArchesShown(Seq<(Guid Owner, Arch Arch)> All, double Metres, HashMap<Guid, (Arch Arch, Seq<Guid> Parts)> Selected, Option<(Guid Owner, ArchFamily Family)> Primary);

internal sealed record ArchState(Arch Arch, Seq<(Key Id, Arch Bay)> Beside, double Metres, Arch Placed) {
    public ArchState(Arch arch, Seq<(Key Id, Arch Bay)> beside, double metres) : this(arch, beside, metres, arch) { }

    private Arch Stored { get; init; } = Placed;
    public Guid Owner { get; private init; }
    public Seq<Guid> Parts { get; private init; }
    public bool Touched { get; init; } = true;
    public Option<ArchDraft> Draft { get; init; }

    [Display(Name = "Thrust line")]
    public bool Thrust { get; init; }
    public Option<ProfileMenu> Menu { get; init; }
    public Option<(Guid Owner, ArchFamily Family)> Primary { get; init; }
    public ArchSnap Snap { get; init; } = ArchSnap.Current;

    // --- [READINGS]

    public double Rise => Arch.Rise;
    public double Span => Arch.Length;
    public double Ramp => Arch.Ramp;

    internal Seq<Placed<double>> WallCourses { get; init; }

    internal Option<(double Start, double Pitch, int Count)> Courses {
        get {
            Arch arch = Arch;
            return toSeq(arch.Wall.Map(static wall => wall.Courses).IfNone(WallCourses)
                .Filter(course => course.X.IsParallelTo(arch.Span.Frame.XAxis) is not 0 && course.Z.IsParallelTo(arch.Span.Frame.ZAxis) is not 0)
                .OrderBy(course => double.Abs(arch.Facing.DistanceTo(course.Origin)))).Head
                .Map(course => (Start: (course.Origin - arch.Span.Frame.Origin) * arch.Up, Pitch: course.Y * arch.Up, Count: int.CreateSaturating(course.Value)))
                .Filter(static course => course.Pitch is not 0d && course.Count > 0);
        }
    }

    internal Seq<double> CourseMarks => Courses.Match(
        Some: course => toSeq(Range(0, course.Count + 1)).Map(index => course.Start + index * course.Pitch).Filter(static at => at >= 0d).Strict(),
        None: () => Arch.Ring.Filter(static ring => ring.CourseHeight > 0d).Map(ring => {
            int first = int.Max(1, int.CreateSaturating(Arch.Stilt / ring.CourseHeight) - ArchRing.MaximumStones);
            return toSeq(Range(first, 2 * ArchRing.MaximumStones)).Map(index => index * ring.CourseHeight).Strict();
        }).IfNone([]));

    public double Heading => Arch.Span.Heading;
    public double Tilt => Arch.Span.Tilt.IfNone(0d);
    public double Ring => Arch.Ring.Map(static ring => ring.Crown).IfNone(0d);
    public double Depth => Arch.Depth;
    public int Bays => Arch.Row.Bays;
    public double Pier => Arch.Pier;
    public ArchType Type => Arch.Shape.Type;
    public string Title => Titled(Arch.Shape);
    public ArchCrown Crown => Arch.Shape.Crown;
    public int Lobes => Arch.Shape.Lobes;
    public ArchFamily Family => Menu.Map(static menu => menu.Family).IfNone(Arch.Shape.Type.Family);

    internal static string Titled(ArchShape shape)
        => toSeq(shape.Named().Filter(static row => row.Name.Source.IsSome).Map(static row => Called(row.Name)).Distinct()) is { IsEmpty: false } names
            ? string.Join(" · ", names) : LocalText.Of(shape.Type.Title).Local;

    [Description("The name in the letters of Rhino's language, as its builders write it where one is recorded")]
    internal static string Called(ArchName name)
        => (LocalText.Culture.TwoLetterISOLanguageName is "fa" ? name.Persian : None).IfNone(() => LocalText.Of(name.Title).Local);

    public double Metre => 1d / Metres;

    public bool Leads => Primary.ForAll(primary => primary.Owner == Owner);

    public ArchSpan Springings => Draft.Map(static draft => draft.Span).IfNone(Arch.Span);

    private bool Named => Draft.Exists(static draft => draft.Named);

    public Option<Scale> Reach => (Named ? Type.Own : Type.Reach).Map(static range => range.ToScale());

    public ArchRing Stone => Arch.Ring.IfNone(() => {
        ArchRing ring = RingProportions.Of(Type).Sized(Span, Metres);
        return ring with { Depth = Arch.Wall.Map(static wall => wall.Depth).IfNone(ring.Depth) };
    });

    public Option<Arch> Other(Detent mark) => mark.Of.Bind(key => Beside.Find(row => row.Id == key)).Map(static row => row.Bay);

    // --- [CHANGES]

    public ArchState With(Arch arch) => this with { Arch = arch, Menu = None };

    public Fin<ArchState> Fitted(Arch arch) {
        Arch next = Draft.IsNone && (!arch.Span.Frame.Equals(Arch.Span.Frame) || arch.Up != Arch.Up || arch.Inward != Arch.Inward)
            ? arch with { Wall = None } : arch;
        return (next.Row.Rail.IsSome && (next.Length, next.Piers) != (Span, Arch.Piers) ? next.Rowed(next.Row) : next.Accepted()).Map(With);
    }

    public Fin<ArchState> Shaped(ArchShape shape) => Fitted(Arch with { Shape = shape });

    public Fin<ArchState> Risen(double rise)
        => !double.IsFinite(rise) ? Fault.Of(MasonryReason.RiseMissing, rise) : Reach.IsSome || Arch.Shape.Rise is 0d
            ? Shaped(Named ? Arch.Shape.Taking(Type, rise / Span) : Arch.Shape.Risen(rise / Span))
            : Arch.Span.Reaching(double.Abs(rise / Arch.Shape.Rise)).Bind(span => Fitted(Arch with { Span = span, Shape = Arch.Shape.Oriented(rise) }));

    public bool Turned => Draft.Exists(static draft => draft.Turned);

    public Fin<ArchState> Spanned(double still, Func<ArchSpan, double, Fin<ArchSpan>> change)
        => change(Springings, Turned ? 1d - still : still).Bind(span => Draft.Match(
            Some: draft => {
                bool faces = draft.Faces(span);
                ArchSpan held = faces ? span : span.Reversed;
                ArchState placed = draft.Dress(Arch with { Span = held });
                return placed.Arch.Accepted().Map(next => With(next) with {
                    Beside = placed.Beside,
                    Draft = draft with { Span = held, Turned = draft.Turned != !faces },
                });
            },
            None: () => Fitted(Arch with { Span = span })));

    private Fin<ArchState> Bay(int bay)
        => Arch.Stood.At(bay).Map(one => this with { Arch = one, Placed = one, Stored = one }).ToFin(Fault.Of(ArchReason.NoArch, bay));

    private Fin<ArchState> Within(Key target, Commit<ArchState> commit, Seq<int> bays)
        => Arch.Varied(bays.Map<(int, Func<Arch, Fin<Arch>>)>(bay => (bay, _ => Bay(bay).Bind(one => commit.Change(target, one)).Map(static one => one.Arch))).Strict()).Map(With);

    public static StateSource<ArchState> OneBay(StateSource<ArchState> row, int bay)
        => new(row.Targets.Map(targets => targets.Filter(static target => target.Value.Touched)
                .Choose(target => target.Value.Bay(bay).ToOption().Map(one => target with { Value = one })).Strict()), row.Changed,
            commit => row.Write(new Commit<ArchState>(commit.Name, (target, state) => state.Touched ? state.Within(target, commit, [bay]) : state))) { Atomic = row.Atomic };

    [Description("The row, where what is written goes to the arches altered on their own as well")]
    public static StateSource<ArchState> EveryBay(StateSource<ArchState> row)
        => row with {
            Write = commit => row.Write(new Commit<ArchState>(commit.Name, (target, state) => commit.Change(target, state)
                .Bind(next => next.Touched ? next.Within(target, commit, next.Arch.Row.Altered) : next))),
        };

    // --- [DOCUMENTS]

    internal static Atom<HashSet<Guid>> Pinned(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(ArchState), static _ => Atom(HashSet<Guid>()));

    public static StateSource<ArchState> Selected(RhinoDoc doc, Option<Guid> touched = default) {
        Atom<HashSet<Guid>> pinned = Pinned(doc);
        StateSource<(Guid Owner, Arch State)> arches = ArchObjects.Definition.Owned(doc, touched);
        HostEvent<Unit> nearby = (HostEvent.Of(ArchObjects.Definition.States(doc).Changed) + ArchSnap.Changed
            + DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.AttributesChanged.In(doc).Signal() + DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.UnitsChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal()).PerTurn().Signal();
        IO<Seq<Guid>> scope = touched.Match(Some: static id => IO.pure(Seq(id)), None: () => arches.Read.Map(static rows => rows.Map(static row => row.Owner)));
        StateSource<bool> thrust = StateSource.Of(
            scope.Map(ids => ids.Exists(pinned.Value.Contains)),
            HostEvent.Of(pinned).Signal().Feed,
            commit => from ids in scope
                      from visible in IO.lift(commit.Change(ids.Exists(pinned.Value.Contains)))
                      from changed in pinned.SwapIO(current => visible ? current.AddRange(ids) : current.RemoveRange(ids))
                      select unit);
        return StateSource.Join(
            StateSource.Join(arches, thrust, StateSource.Held(Option<ProfileMenu>.None),
                static (owned, shown, menu) => (Owned: owned, Thrust: shown, Menu: menu), static held => held),
            new StateReading<ArchesShown>(Read(doc), nearby.Feed),
            (one, read) => {
                (Arch current, Seq<Guid> parts) = read.Selected.Find(one.Owned.Owner).IfNone((one.Owned.State, Seq(one.Owned.Owner)));
                return new ArchState(current, Nearest(current, read.All), read.Metres) {
                    Owner = one.Owned.Owner, Parts = parts, Stored = one.Owned.State, Touched = touched.ForAll(one.Owned.Owner.Equals),
                    Thrust = one.Thrust, Menu = one.Menu, Primary = read.Primary, Snap = ArchSnap.Current,
                };
            },
            static state => ((state.Owner, state.Arch == state.Placed ? state.Stored : state.Arch), state.Thrust, state.Menu));
    }

    public static Seq<(Key Id, Arch Bay)> Nearest(Arch arch, Seq<(Guid Owner, Arch Arch)> all) {
        Point3d at = arch.Span.Frame.Origin;
        return toSeq(all.Bind(row => row.Arch.Stood.Map((bay, index) => (
            Id: new Key.Ordinal((uint)index).Under(new Key.Named(row.Owner.ToString("N"))), Bay: bay, Distance: bay.Span.DistanceTo(at))))
            .OrderBy(static row => row.Distance).Select(static row => (row.Id, row.Bay))).Strict();
    }

    internal static Option<RhinoObject> OwnerOf(RhinoObject member)
        => ArchObjects.Definition.OwnerOf(member).Filter(static owner => ArchObjects.Definition.State(owner).IsSucc);

    internal static Seq<RhinoObject> OwnersOf(Seq<RhinoObject> members)
        => ArchObjects.Definition.OwnersOf(members).Filter(static owner => ArchObjects.Definition.State(owner).IsSucc).Strict();

    internal static IO<Seq<Guid>> SelectedOwners(RhinoDoc doc)
        => new ObjectTarget.Selected(GripTargets.Owners, IncludeSubObjects: true).In(doc)
            .Map(static selected => OwnersOf(selected).Map(static owner => owner.Id).Strict());

    public static IO<ArchesShown> Read(RhinoDoc doc, bool includeSelected = false)
        => (from all in ArchObjects.Definition.States(doc).Read
            from owners in SelectedOwners(doc)
            let selectedIds = toHashSet(owners)
            let rows = all.Filter(row => row.Owner.Visible || selectedIds.Contains(row.Owner.Id))
                .Map(row => (row.Owner, Arch: WallOpening.Current(doc, row.Owner.Id, row.State))).Strict()
            let selected = toHashMap(rows.Filter(row => selectedIds.Contains(row.Owner.Id))
                .Map(static row => (row.Owner.Id, (row.Arch, Parts: ArchObjects.Definition.ObjectIds(row.Owner)))))
            select new ArchesShown(
                rows.Filter(row => includeSelected || !selectedIds.Contains(row.Owner.Id)).Map(static row => (Owner: row.Owner.Id, row.Arch)).Strict(),
                LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters), selected,
                owners.Choose(owner => selected.Find(owner).Map(held => (Owner: owner, held.Arch.Shape.Type.Family))).Head)).OnMainThread;
}
