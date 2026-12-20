using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Masonry;
using Arches.Placement;
using Arches.Profiles;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rhino;
using SuperLinq;

namespace Arches.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ProfileMenu(ArchFamily Family, Option<Guid> Viewport = default, int Row = 0);

internal sealed record ArchState(Arch Arch, Seq<Arch> Beside, double Metres, Arch Placed) {
    public ArchState(Arch arch, Seq<Arch> beside, double metres) : this(arch, beside, metres, arch) { }

    public Guid Owner { get; private init; }
    public bool Touched { get; init; } = true;
    public Option<ArchDraft> Draft { get; init; }

    [Display(Name = "Thrust line")]
    public bool Thrust { get; init; }
    public Option<ProfileMenu> Menu { get; init; }
    public Option<(Guid Owner, ArchFamily Family)> Primary { get; init; }
    public ArchIncrements Increments { get; init; } = ArchIncrements.Current;

    // --- [VALUES]

    public double Rise => Arch.Rise;
    public double Span => Arch.Length;
    public double Heading => Arch.Span.Heading;
    public double Tilt => Arch.Span.Tilt.IfNone(0d);
    public double Ring => Arch.Ring.Map(static ring => ring.Crown).IfNone(0d);
    public double Depth => Arch.Ring.Map(static ring => ring.Depth).IfNone(0d);
    public int Bays => Arch.Row.Bays;
    public double Pier => Arch.Pier;
    public ArchType Type => Arch.Shape.Type;
    public ArchCrown Crown => Arch.Shape.Crown;
    public int Lobes => Arch.Shape.Lobes;
    public ArchFamily Family => Menu.Map(static menu => menu.Family).IfNone(Arch.Shape.Type.Family);

    public double Metre => 1d / Metres;

    private bool Named => Draft.Exists(static draft => draft.Named);

    public Option<Scale> Reach => Named ? Type.Own : Type.Reach;

    public ArchRing Stone => Arch.Ring.IfNone(() => Walled(ArchRing.Shares(Arch.Shape).Sized(Span, Metres)));

    public ArchRing Walled(ArchRing ring) => ring with { Depth = Arch.Wall.Map(static wall => wall.Depth).IfNone(ring.Depth) };

    public Option<Arch> Other(Landmark mark) => mark.Of.Bind(static key => key is Key.Ordinal { Index: var index } ? Some((int)index) : None).Bind(index => Beside.At(index));

    // --- [CHANGES]

    public ArchState With(Arch arch) => this with { Arch = arch, Menu = None };

    public Fin<ArchState> Fitted(Arch arch) {
        Arch next = Draft.IsNone && (!arch.Span.Frame.Equals(Arch.Span.Frame) || arch.Up != Arch.Up || arch.Inward != Arch.Inward)
            ? arch with { Wall = None } : arch;
        return (next.Row.Rail.IsSome && (next.Length, next.Pier) != (Span, Pier) ? next.Rowed(next.Row) : next.Accepted()).Map(With);
    }

    public Fin<ArchState> Shaped(ArchShape shape) => Fitted(Arch with { Shape = shape });

    public Fin<ArchState> Risen(double rise)
        => !double.IsFinite(rise) ? Fault.Of(ArchReason.Degenerate, rise) : Reach.IsSome || Arch.Shape.Rise is 0d
            ? Shaped(Named ? new ArchShape(Type, Crown, Lobes, rise / Span) : Arch.Shape.Risen(rise / Span))
            : Arch.Span.Reaching(double.Abs(rise / Arch.Shape.Rise)).Bind(span => Fitted(Arch with { Span = span, Shape = Arch.Shape.Oriented(rise) }));

    public bool Turned => Draft.Exists(static draft => draft.Turned);

    public Fin<ArchState> Spanned(double still, Func<ArchSpan, double, Fin<ArchSpan>> change)
        => change(Draft.Map(static draft => draft.Span).IfNone(Arch.Span), Turned ? 1d - still : still).Bind(span => Draft.Match(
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

    // --- [DOCUMENTS]

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<HashSet<Guid>>> s_pinned = [];

    internal static Atom<HashSet<Guid>> Pinned(RhinoDoc doc) => s_pinned.GetValue(doc, static _ => Atom(HashSet<Guid>()));

    public static StateSource<ArchState> Selected(RhinoDoc doc, Option<Guid> touched = default) {
        Atom<HashSet<Guid>> pinned = Pinned(doc);
        StateSource<(Guid Owner, Arch State)> raw = Arch.Definition.Owned(doc, touched);
        (Guid Owner, Arch State) Current((Guid Owner, Arch State) row) => (row.Owner, WallOpening.Current(doc, row.Owner, row.State));
        StateSource<(Guid Owner, Arch State)> arches = raw with {
            Read = raw.Read.Bind(rows => IO.lift(() => rows.Map(Current).Strict()).OnMainThread),
            Write = commit => raw.Write(commit with {
                Change = row => {
                    (Guid Owner, Arch State) current = Current(row);
                    return commit.Change(current).Map(next => next == current ? row : next);
                }
            }),
        };
        HostEvent<Unit> nearby = (HostEvent.Of(Arch.Definition.States(doc).Changed) + ArchIncrements.Changed
            + DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.UnitsChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal()).PerTurn().Signal();
        IO<Seq<Guid>> scope = touched.Match(Some: static id => IO.pure(Seq(id)), None: () => arches.Read.Map(static rows => rows.Map(static row => row.Owner)));
        StateSource<bool> thrust = new(
            scope.Map(ids => Seq(ids.Exists(pinned.Value.Contains))),
            HostEvent.Of(pinned).Signal().Feed,
            commit => from ids in scope
                      from visible in IO.lift(commit.Change(ids.Exists(pinned.Value.Contains)))
                      from changed in pinned.SwapIO(current => visible ? current.AddRange(ids) : current.RemoveRange(ids))
                      select unit);
        return StateSource.Join(
            StateSource.Join(arches, thrust, StateSource.Held(Option<ProfileMenu>.None),
                static (owned, shown, menu) => (Owned: owned, Thrust: shown, Menu: menu), static held => held),
            new StateReading<(Seq<Arch> All, double Metres, Option<(Guid Owner, ArchFamily Family)> Primary)>(Read(doc), nearby.Feed),
            (one, read) => new ArchState(one.Owned.State, Nearest(one.Owned.State, read.All), read.Metres) {
                Owner = one.Owned.Owner, Touched = touched.ForAll(one.Owned.Owner.Equals), Thrust = one.Thrust, Menu = one.Menu,
                Primary = read.Primary, Increments = ArchIncrements.Current,
            },
            static state => ((state.Owner, state.Arch), state.Thrust, state.Menu));
    }

    public static Seq<Arch> Nearest(Arch arch, Seq<Arch> all) {
        Point3d at = arch.Span.Frame.Origin;
        double Distance(Arch other) {
            Line baseline = new(other.Span.Start, other.Span.End);
            return baseline.ClosestPoint(at, limitToFiniteSegment: true).DistanceToSquared(at);
        }

        return toSeq(all.Map(other => other.Stood.Map(bay => (Bay: bay, Distance: Distance(bay))).MinBy(static item => item.Distance))
            .PartialSortBy(count: 4, static item => item.Distance).Select(static item => item.Bay)).Strict();
    }

    public static IO<(Seq<Arch> All, double Metres, Option<(Guid Owner, ArchFamily Family)> Primary)> Read(RhinoDoc doc, bool includeSelected = false)
        => (from view in IO.lift(() => Optional(doc.Views.ActiveView))
            from viewport in view.Traverse(active => Scopes.Acquired(Calls.Of(() => active.ActiveViewport))).As()
            from all in Arch.Definition.States(doc).Read
            let selected = all.Filter(static row => row.Owner.IsSelected(checkSubObjects: false) is not 0)
            let neighbours = all.Filter(row => (includeSelected || row.Owner.IsSelected(checkSubObjects: false) is 0)
                && viewport.ForAll(seen => seen.IsVisible(row.Owner.Geometry.GetBoundingBox(accurate: false))
                    || Arch.Definition.ObjectIds(row.Owner).Tail.Exists(id => doc.Objects.FindId(id) is { } member && seen.IsVisible(member.Geometry.GetBoundingBox(accurate: false)))))
            select (
                All: neighbours.Map(row => WallOpening.Current(doc, row.Owner.Id, row.State)).Strict(),
                Metres: LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters),
                Primary: selected.Head.Map(static row => (row.Owner.Id, row.State.Shape.Type.Family)))).Bracket().OnMainThread;

}
