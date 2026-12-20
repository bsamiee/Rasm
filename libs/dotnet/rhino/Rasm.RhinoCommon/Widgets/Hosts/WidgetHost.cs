using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum WidgetNeeds {
    None = 0,
    DocumentObject = 1 << 0,
    UnselectableObject = 1 << 1,
    GripStatus = 1 << 2,
    GripDeletion = 1 << 3,
    GripConstraint = 1 << 4,
    Wheel = 1 << 5,
    Keys = 1 << 6,
    DepthOrder = 1 << 7,
    OneViewport = 1 << 8,
    Output = 1 << 9,
    Cursor = 1 << 10,
    Transition = 1 << 11,
    KernedText = 1 << 12,
    Painting = 1 << 13,
    Metal = 1 << 14,
    SurfacePreview = 1 << 15,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectName(string Singular, string Plural);

public closed record ViewScope {
    public sealed record Every : ViewScope;

    public sealed record Active : ViewScope;

    public sealed record One(ViewportTarget Target) : ViewScope;

    internal ViewportSet Set => this switch {
        Every => new ViewportSet.Every(ViewTypeFilter.All, Details: true),
        Active => new ViewportSet.One(new ViewportTarget.Active()),
        One { Target: var target } => new ViewportSet.One(target),
    };
}

public sealed record GripInstallation<TState>(ObjectRevision Source, RhinoObject Installed, Option<TState> PreparedState) where TState : notnull {
    public bool IsCopy => Source.Id != Installed.Id;
}

public closed record GripStatePublication<TState> where TState : notnull {
    public sealed record Source : GripStatePublication<TState>;

    public sealed record Shell : GripStatePublication<TState>;

    public sealed record Installed(Func<GripInstallation<TState>, IO<Unit>> Publish) : GripStatePublication<TState>;

    internal IO<Unit> Published(GripInstallation<TState> edit, IO<Unit> write)
        => this switch {
            Source when edit.IsCopy => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, edit)),
            Source => write,
            Shell => unitIO,
            Installed publication => publication.Publish(edit),
        };
}

public sealed record ObjectResponses<TState> where TState : notnull {
    public Option<Func<TState, Transform, Fin<TState>>> Transformed { get; init; }
    public Option<Func<Transform, IO<Unit>>> Transforming { get; init; }
    public Option<Func<TState, Seq<uint>, Fin<TState>>> GripsDeleted { get; init; }
    public Option<Func<Guid, IO<Unit>>> Removed { get; init; }
    public Option<Func<Guid, IO<Unit>>> Detached { get; init; }
    public Option<Func<TState, Fidelity, IO<RhinoObject>>> Replaced { get; init; }
    public GripStatePublication<TState> GripPublication { get; init; } = new GripStatePublication<TState>.Source();
}

public closed record WidgetHost {
    public sealed record Overlay : WidgetHost {
        public Option<RhinoDoc> Document { get; init; }
        public ViewScope View { get; init; } = new ViewScope.Every();
        public Option<Guid> Owner { get; init; }
        public Option<Func<RhinoView, bool>> Viewports { get; init; }
        public Option<Func<ViewportRef, bool>> Viewport { get; init; }
        public bool UseManaged { get; init; }

        internal bool Restricted => View is not ViewScope.Every || Viewports.IsSome || Viewport.IsSome;

        internal bool Includes(RhinoView view)
            => view.Document is { IsClosing: false } owner && Document.ForAll(document => document.RuntimeSerialNumber == owner.RuntimeSerialNumber);

        internal IO<Seq<RhinoDoc>> Documents => IO.lift(() => Document.Map(static doc => Seq(doc))
            .IfNone(static () => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: false))).Filter(static doc => !doc.IsHeadless && !doc.IsClosing)).OnMainThread;

        internal IO<HashSet<(Guid Id, uint View)>> Sites
            => Documents.Bind(documents => documents.MapM(doc => Resolve(this, doc)
                    .Map(static rows => rows.Map(static row => (row.Id, row.View.RuntimeSerialNumber)).Strict()).Bracket()))
                .Map(static ports => toHashSet(ports.Bind(static ids => ids)));

        internal HostEvent<Unit> Changed
            => ((RhinoCommon.Viewport.Viewports.Topology
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Modified += handler, static handler => RhinoView.Modified -= handler))
                .Choose(args => Conversions.Present(args.View?.Document is null || Includes(args.View), unit))
                + RhinoCommon.Viewport.Viewports.DetailChanged.Choose(args => Conversions.Present(args.PageView is { } page && Includes(page), unit))
                + RhinoCommon.Viewport.Viewports.PageChanged.Choose(args => Conversions.Present(Document.ForAll(doc => doc.RuntimeSerialNumber == args.DocumentSerialNumber), unit)))
                .PerTurn().Signal();
    }

    public sealed record DocumentObject(RhinoDoc Document, ObjectName Name) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool MovesWithAssociated { get; init; }
        public Option<ObjectAttributes> Attributes { get; init; }
    }

    public sealed record Unselectable(RhinoDoc Document, ObjectName Name) : WidgetHost;

    public sealed record Grips(RhinoDoc Document, Guid Object) : WidgetHost {
        public bool UseManaged { get; init; }
    }

    public sealed record Drawn(RhinoDoc Document) : WidgetHost;

    // --- [DOCUMENTS]

    internal Option<RhinoDoc> Held
        => this switch {
            Overlay { Document: var document } => document,
            DocumentObject { Document: var document } => Some(document),
            Unselectable { Document: var document } => Some(document),
            Grips { Document: var document } => Some(document),
            Drawn { Document: var document } => Some(document),
        };

    internal Fin<RhinoDoc> Active => (Held || Optional(RhinoDoc.ActiveDoc)).ToFin(Fault.Of(RhinoReason.Missing, GetType()));

    internal Option<ObjectName> Named
        => this switch {
            DocumentObject { Name: var name } => Some(name),
            Unselectable { Name: var name } => Some(name),
            Overlay or Grips or Drawn => None,
        };

    internal static IO<Seq<ViewportRef>> Resolve(Overlay overlay, RhinoDoc document)
        => (Viewports.Resolve(document, overlay.View.Set) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<ViewportRef>())))
            .Map(views => views.Filter(view => overlay.Includes(view.View) && overlay.Viewports.ForAll(shows => shows(view.View))
                && overlay.Viewport.ForAll(shows => shows(view))).Strict()).OnMainThread;

    internal IO<Option<bool>> Presentation(Guid viewport, RhinoDoc document, Func<bool> open, Func<uint, bool> adopted)
        => IO.lift(() => {
            using RhinoViewport? port = viewport != Guid.Empty && this is not Drawn && open() ? RhinoViewport.FromId(viewport) : null;
            return port?.ParentView is { Document: { IsClosing: false } owner } view && (this is Overlay overlay
                ? overlay.Includes(view) : owner.RuntimeSerialNumber == document.RuntimeSerialNumber)
                ? Some((Document: owner, View: view.RuntimeSerialNumber)) : Option<(RhinoDoc Document, uint View)>.None;
        }).Bind(site => site.Match(
            Some: row => this is Overlay { Restricted: true } overlay
                ? Resolve(overlay, row.Document).Map(ports => ports.Exists(port => port.Id == viewport && port.View.RuntimeSerialNumber == row.View)
                    && open() ? Some(adopted(row.View)) : Option<bool>.None).Bracket()
                : IO.pure(open() ? Some(adopted(row.View)) : Option<bool>.None),
            None: static () => IO.pure(Option<bool>.None))).OnMainThread;

    // --- [MOUNTING]

    internal IO<(ShownWidget Shown, IO<Unit> Refreshed)> Mount<TState>(WidgetSource<TState>.State source, RhinoDoc document,
        IO<(Widget Widget, WidgetState<TState> State)> define, Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> readiness,
        IO<Unit> retire, WidgetNeeds requirements, Store<TState> store, Action<Widget, WidgetState<TState>> adopted) where TState : notnull
        => define.Bind(first => {
            WidgetNeeds Requested(Widget widget) => requirements | Needs(widget, source.Responses.GripsDeleted.IsSome);
            WidgetNeeds Unserved(Widget widget) => Requested(widget) & ~(WidgetNeeds.OneViewport | WidgetNeeds.Output);
            return Native.Available && this is not (Overlay { UseManaged: true } or Grips { UseManaged: true })
                ? WidgetPeer<TState>.Mount(source, document, first, define, pictures, readiness, retire, store, adopted).Map(static peer => (peer.Widget, peer.Refreshed))
                : this switch {
                    DocumentObject or Unselectable => IO.fail<(ShownWidget, IO<Unit>)>(Fault.Of(RhinoReason.Unavailable, Requested(first.Widget))),
                    Grips grips => GripHost.Open(source, grips, first, define, pictures, readiness, Unserved, retire, store, adopted),
                    Overlay or Drawn => OverlayHost<TState>.Open(source, document, first, define, pictures, readiness, Unserved, retire, new EditSamples(), adopted)
                        .Map(static hosted => (hosted.Shown, hosted.Refreshed)),
                };
        });

    internal static IO<ShownWidget> Follow<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Each each) where TState : notnull
        => Follow(definition, (doc, _) => each.In(doc), static _ => IO.pure(HashMap((Guid.Empty, 0u))), static _ => HostEvent.Empty<Unit>());

    internal static IO<ShownWidget> Follow<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Following following) where TState : notnull
        => Follow(definition, following.In,
            doc => new ObjectTarget.Selected(GripTargets.Owners, IncludeSubObjects: true).In(doc)
                .Map(selected => toHashMap(selected.Choose(following.OwnerOf)
                    .Filter(owner => !owner.IsDeleted && owner.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                        && doc.Objects.FindId(owner.Id)?.RuntimeSerialNumber == owner.RuntimeSerialNumber)
                    .Map(static owner => (owner.Id, owner.RuntimeSerialNumber)).Distinct())),
            static doc => DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.ObjectReplaced.In(doc).Signal()
                + DocumentEvents.ObjectAdded.In(doc).Signal() + DocumentEvents.ObjectDeleted.In(doc).Signal() + DocumentEvents.ObjectUndeleted.In(doc).Signal()
                + DocumentEvents.GroupsChanged.In(doc).Signal() + DocumentEvents.AttributesChanged.In(doc).Signal());

    private sealed record Installation(EnvIO Scope, Option<uint> Serial, ShownWidget Widget);

    private static IO<ShownWidget> Follow<TState>(WidgetDefinition<TState> definition, Func<RhinoDoc, Guid, WidgetSource<TState>.State> source,
        Func<RhinoDoc, IO<HashMap<Guid, uint>>> owners, Func<RhinoDoc, HostEvent<Unit>> changes) where TState : notnull
        => from children in IO.lift(static () => Ref(HashMap<(uint Document, Guid Owner), Owned<Installation>>()))
           from followed in DocumentEvents.Each(doc => IO.env.Bind(scope => {
               uint document = doc.RuntimeSerialNumber;
               IO<Unit> Remove(Func<Guid, Installation, bool> retire)
                   => atomicIO(() => {
                       HashMap<(uint Document, Guid Owner), Owned<Installation>> removed = children.Value.Filter((key, held) =>
                           key.Document == document && retire(key.Owner, held.Value));
                       _ = children.Swap(rows => rows.RemoveRange(removed.Keys));
                       return toSeq(removed.Values).Map(static held => held.Release);
                   }).Bind(static releases => Calls.Each(releases).Map(unit)).Uninterrupted;
               IO<Unit> Install(Guid id, uint serial) {
                   WidgetSource<TState>.State state = source(doc, id);
                   WidgetHost host = state.Host is Overlay overlay ? overlay with { Document = Some(doc), Owner = overlay.Owner || Conversions.Present(id) } : state.Host;
                   return Scopes.Replace(children, (document, id), definition.Shown(state with { Host = host })
                       .Map(widget => new Installation(scope, host is Grips ? None : Conversions.Present(serial), widget))).Map(unit);
               }

               IO<Unit> Reconcile(HashMap<Guid, uint> selected)
                   => Remove((id, held) => !ReferenceEquals(scope, held.Scope) || !selected.Find(id).Exists(serial => held.Serial.ForAll(serial.Equals)))
                       >> Calls.Each(toSeq(selected.AsIterable()).Map(row => IO.lift(() => !children.Value.ContainsKey((document, row.Key))
                               && !doc.IsClosing && (row.Key == Guid.Empty || doc.Objects.FindId(row.Key)?.RuntimeSerialNumber == row.Value))
                           .Bind(missing => missing ? Install(row.Key, row.Value) : unitIO))).Map(unit);

               IO<Unit> reconcile = IO.lift(() => doc.IsClosing).Bind(closing => closing ? unitIO : owners(doc).Bind(Reconcile)).Scoped(Some(scope)).OnMainThread;
               return Scopes.Released(Remove((_, held) => ReferenceEquals(scope, held.Scope)))
                   >> MainLoop.Mailbox<Unit, Unit>(_ => reconcile).Bind(post => changes(doc).Within(change => post(unit, change))) >> reconcile;
           }))
           from shown in Joined(children)
           select shown;

    private static IO<ShownWidget> Joined(Ref<HashMap<(uint Document, Guid Owner), Owned<Installation>>> children)
        => from scope in IO.env
           from pictures in IO.lift(static () => Ref(HashMap<uint, CameraSample>()))
           from watch in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let widgets = children.ValueIO.Map(static rows => toSeq(rows.Values).Map(static owned => owned.Value.Widget).Strict())
           let observe = Scopes.Replace(watch, widgets.Bind(rows => {
               Seq<Ref<HashMap<uint, CameraSample>>> sources = rows.Map(static widget => widget.Pictures).Strict();
               IO<Unit> merge = pictures.Exchange(_ => sources.Fold(HashMap<uint, CameraSample>(), static (all, source) => all + source.Value)).Map(unit);
               return Monoid.combine(sources.Map(static source => HostEvent.Of(source).Signal())).Within(_ => merge) >> merge;
           })).Scoped(Some(scope))
           from observed in HostEvent.Of(children).Within(_ => observe)
           from initial in observe
           select new ShownWidget(widgets.Bind(static rows => rows.MapM(static shown => shown.Bounds))
               .Map(static bounds => bounds.Fold(BoundingBox.Empty, BoundingBox.Union)), WidgetNeeds.None) {
               Pictures = pictures,
               Targets = children.ValueIO.Bind(static rows => toSeq(rows.AsIterable()).MapM(static row =>
                   row.Value.Value.Widget.Targets.Map(targets => (row.Key.Document, row.Key.Owner, Targets: targets)))).Map(JoinedTargets),
               ViewBounds = viewport => widgets.Bind(rows => rows.MapM(shown => shown.BoundsIn(viewport))).Map(static bounds =>
                   bounds.Somes().Fold(Option<BoundingBox>.None, static (all, box) => Some(all.Map(prior => BoundingBox.Union(prior, box)).IfNone(box)))),
               CurrentNeeds = widgets.Bind(static rows => rows.MapM(static shown => shown.UnservedNow))
                   .Map(static needs => needs.Fold(WidgetNeeds.None, static (all, next) => all | next)),
               Painted = pipeline => widgets.Bind(rows => rows.IterM(shown => shown.Draw(pipeline))),
               ViewInput = viewport => widgets.Bind(rows => rows.ExistsM(shown => shown.AcceptsInputIn(viewport))),
               Presented = JoinedPresentation(children, static shown => shown.Presentation),
               Refreshed = JoinedPresentation(children, static shown => shown.Refresh()),
               IsAdopting = () => children.Value.Values.Any(static owned => !owned.Value.Widget.IsPresented),
           };

    private static HashMap<Key, Point3d> JoinedTargets(Seq<(uint Document, Guid Owner, HashMap<Key, Point3d> Targets)> rows) {
        Seq<(Key Key, Point3d Point)> points = rows.Bind(static row => toSeq(row.Targets.AsIterable()).Map(static pair => (pair.Key, pair.Value))).Strict();
        HashMap<Key, Point3d> unique = toHashMap(toSeq(points.GroupBy(static point => point.Key))
            .Choose(static group => toSeq(group.Take(2)) is [var only] ? Some(only) : None));
        return unique.AddOrUpdateRange(rows.Bind(static row => {
            Key document = new Key.Ordinal(row.Document);
            Key owner = row.Owner == Guid.Empty ? document : new Key.Named(row.Owner.ToString("N")).Under(document);
            return toSeq(row.Targets.AsIterable()).Map(pair => (pair.Key.Under(owner), pair.Value));
        }));
    }

    private static IO<WidgetPresentation> JoinedPresentation(Ref<HashMap<(uint Document, Guid Owner), Owned<Installation>>> children,
        Func<ShownWidget, IO<WidgetPresentation>> request)
        => children.ValueIO.Bind(rows => toSeq(rows.AsIterable()).MapM(row => request(row.Value.Value.Widget)
            .Map(receipt => (row.Key, row.Value, Receipt: receipt)))).Map(requests => {
                Seq<WidgetPresentation> Current() => requests.Choose(row => children.Value.Find(row.Key)
                    .Filter(held => ReferenceEquals(held, row.Value)).Map(_ => row.Receipt)).Strict();
                return new WidgetPresentation(viewport => IO.lift(Current).Bind(active => active.MapM(shown => shown.PresentationIn(viewport)))
                    .Map(static results => results.Somes().Fold(Option<bool>.None, static (all, next) => Some(all.ForAll(identity) && next))),
                    IO.lift(Current).Bind(active => Calls.Each(active.Map(static shown => shown.Interrupt()))).Map(static outcomes => outcomes.Exists(identity)),
                    () => Current().Exists(static shown => shown.IsHeld));
            });

    private enum RefreshState { Closed, Idle, Queued, Drawing, Dirty }

    internal static IO<IO<Unit>> Refresh(IO<Unit> draw)
        => from state in Scopes.Acquired(IO.lift(static () => Ref(RefreshState.Idle)), frame => frame.Exchange(static _ => RefreshState.Closed).Map(unit))
           select state.Exchange(static frame => frame switch {
               RefreshState.Idle => RefreshState.Queued,
               RefreshState.Drawing => RefreshState.Dirty,
               _ => frame,
           }).Bind(prior => prior is RefreshState.Idle ? Queued(state, draw) : unitIO).Uninterrupted;

    private static IO<Unit> Queued(Ref<RefreshState> state, IO<Unit> draw)
        => MainLoop.Post(state.Exchange(static frame => frame is RefreshState.Queued ? RefreshState.Drawing : frame)
            .Bind(prior => prior is RefreshState.Queued ? IO.lift(() => ignore(Session.StartAsync(draw.Ensuring(
                state.Exchange(static frame => frame switch {
                    RefreshState.Drawing => RefreshState.Idle,
                    RefreshState.Dirty => RefreshState.Queued,
                    _ => frame,
                }).Bind(frame => frame is RefreshState.Dirty ? Queued(state, draw) : unitIO).Uninterrupted), nameof(Refresh)))) : unitIO));

    // --- [NEEDS]

    private WidgetNeeds Needs(Widget widget, bool deletesGrips)
        => widget.Parts.Zip(widget.Styles(WidgetStyleSheet.Empty)).Fold((this switch {
            DocumentObject => WidgetNeeds.DocumentObject,
            Unselectable => WidgetNeeds.UnselectableObject,
            Grips => WidgetNeeds.GripStatus | (deletesGrips ? WidgetNeeds.GripDeletion : WidgetNeeds.None),
            Overlay { View: ViewScope.One } => WidgetNeeds.OneViewport,
            Overlay or Drawn => WidgetNeeds.None,
        }) | (widget.ParticipatesInOutput ? WidgetNeeds.Output : WidgetNeeds.None), (needs, row) => needs
            | (row.First is { Input: not PartInput.Passive } or { Click.IsSome: true } or { Secondary.IsSome: true } ? WidgetNeeds.Keys : WidgetNeeds.None)
            | (row.First is { Step.IsSome: true } or { Scroll.IsSome: true } or { Fields.IsEmpty: false } ? WidgetNeeds.Wheel : WidgetNeeds.None)
            | (row.First.Input is PartInput.Carry ? WidgetNeeds.Cursor : WidgetNeeds.None)
            | (this is Grips && row.First.Input is PartInput.Hold { Drag: var drag }
                && (drag.Guide.Constraint.IsSome || drag.Motions.Exists(static motion => Handles.Ranged(motion.By).IsSome)) ? WidgetNeeds.GripConstraint : WidgetNeeds.None)
            | (row.Second.Depth.IsSome || row.Second.OccludedOpacity.Exists(static opacity => opacity > 0d)
                || row.Second.GhostedOpacity.Exists(static opacity => opacity > 0d) ? WidgetNeeds.DepthOrder : WidgetNeeds.None)
            | (row.Second.Transition.IsSome || row.Second.Leave.IsSome || row.Second.States.Values.Exists(static state => state.Transition.IsSome)
                ? WidgetNeeds.Transition : WidgetNeeds.None)
            | (row.Second.Tracking.IsSome || row.Second.Uppercase.Exists(static held => held) ? WidgetNeeds.KernedText : WidgetNeeds.None)
            | row.First.Primitives.Fold(WidgetNeeds.None, static (features, primitive) => features | (primitive switch {
                Primitive.Geometry geometry when geometry.Display != default || geometry.Material.IsSome => WidgetNeeds.SurfacePreview,
                Primitive.Painting => WidgetNeeds.Painting,
                Primitive.Field or Primitive.Burst or Primitive.Inset.Model or Primitive.Inset.Texture or CameraPicture => WidgetNeeds.Metal,
                Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Samples
                    or Primitive.Ruler or Primitive.Shape or Primitive.Label or Primitive.Inset.Pixels or Primitive.Image or Primitive.Object or Primitive.Grip => WidgetNeeds.None,
            })));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetFocus(Atom<Option<(Guid Viewport, Key Target)>> observed) {
    private Option<(Guid Viewport, Key Target)> _owned;

    internal Unit Claim(Guid viewport, Key target) {
        return _owned.Exists(held => held.Viewport == viewport && held.Target == target && Owns(observed.Value, _owned))
            ? unit
            : Claimed();

        Unit Claimed() {
            Option<(Guid Viewport, Key Target)> next = Some((viewport, target with { }));
            _owned = next;
            return ignore(observed.Swap(_ => next));
        }
    }

    internal Unit Retain(Func<Guid, Key, bool> accepts)
        => _owned.ForAll(held => accepts(held.Viewport, held.Target)) ? unit : Release();

    internal Unit Release() {
        Option<(Guid Viewport, Key Target)> prior = _owned;
        _owned = None;
        return ignore(observed.Swap(held => Owns(held, prior) ? None : held));
    }

    private static bool Owns(Option<(Guid Viewport, Key Target)> observed, Option<(Guid Viewport, Key Target)> owned)
        => observed.Exists(held => owned.Exists(owner => held.Viewport == owner.Viewport && ReferenceEquals(held.Target, owner.Target)));
}
