using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Traversals;
using Rasm.Skia.Editing;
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

public sealed record ObjectResponses<TState> where TState : notnull {
    public Option<Func<TState, Transform, Fin<TState>>> Transformed { get; init; }
    public Option<Func<Transform, IO<Unit>>> Transforming { get; init; }
    public Option<Func<TState, Seq<uint>, Fin<TState>>> GripsDeleted { get; init; }
    public Option<Func<Guid, IO<Unit>>> Removed { get; init; }
    public Option<Func<Guid, IO<Unit>>> Detached { get; init; }
    public Option<Func<TState, Fidelity, IO<RhinoObject>>> Replaced { get; init; }
}

public closed record WidgetHost {
    public sealed record Overlay : WidgetHost {
        public Option<RhinoDoc> Document { get; init; }
        public ViewScope View { get; init; } = new ViewScope.Every();
        public Option<Guid> Owner { get; init; }
        public Option<Func<RhinoView, bool>> Viewports { get; init; }

        internal bool Restricted => View is not ViewScope.Every || Viewports.IsSome;

        internal bool Includes(RhinoView view)
            => Document.ForAll(document => Conversions.Serial(view.Document) == Some(document.RuntimeSerialNumber));

        internal IO<Seq<RhinoDoc>> Documents => IO.lift(() => Document.Map(static doc => Seq(doc))
            .IfNone(static () => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: false))).Filter(static doc => !doc.IsHeadless)).OnMainThread;

        internal IO<HashSet<Guid>> Ports
            => Documents.Bind(documents => documents.MapM(doc => Resolve(this, doc).Map(static rows => rows.Map(static row => row.Id).Strict()).Bracket()))
                .Map(static ports => toHashSet(ports.Bind(static ids => ids)));

        internal HostEvent<Unit> Changed
            => (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Modified += handler, static handler => RhinoView.Modified -= handler))
                .Choose(args => Conversions.Present(args.View.Document is null || Includes(args.View), unit))
                .Combine(Viewport.Viewports.DetailChanged.Choose(args => Conversions.Present(args.PageView is { } page && Includes(page), unit)))
                .PerTurn().Signal();
    }

    public sealed record DocumentObject(RhinoDoc Document, ObjectName Name) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool MovesWithAssociated { get; init; }
        public Option<ObjectAttributes> Attributes { get; init; }
    }

    public sealed record Unselectable(RhinoDoc Document, ObjectName Name) : WidgetHost;

    public sealed record Grips(RhinoDoc Document, Guid Object) : WidgetHost;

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
            .Map(views => views.Filter(view => overlay.Viewports.ForAll(shows => shows(view.View))).Strict());

    // --- [MOUNTING]

    internal IO<(ShownWidget Shown, IO<Unit> Refreshed)> Mount<TState>(WidgetSource<TState>.State source, RhinoDoc document,
        IO<(Widget Widget, WidgetState<TState> State)> define, Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.FrameKey, bool>> readiness,
        IO<Unit> retire, WidgetNeeds requirements, IO<TState> draft) where TState : notnull
        => define.Bind(first => {
            WidgetNeeds needs = requirements | Needs(first.Widget, source.Responses.GripsDeleted.IsSome);
            return Native.Available && (needs is not WidgetNeeds.None || this is Drawn)
                ? WidgetPeer<TState>.Mount(source, document, first, define, pictures, readiness, retire).Map(static peer => (peer.Widget, peer.Refreshed))
                : this switch {
                    DocumentObject or Unselectable => IO.fail<(ShownWidget, IO<Unit>)>(Fault.Of(RhinoReason.Unavailable, needs)),
                    Grips grips => GripHost.Open(source, grips, first.Widget, define.Map(static row => row.Widget), pictures, needs, retire, draft),
                    Overlay or Drawn => OverlayHost<TState>.Open(source, document, first.Widget, define.Map(static row => row.Widget), pictures, needs, retire, new EditSamples()),
                };
        });

    internal static IO<ShownWidget> Follow<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Each each) where TState : notnull
        => Follow(definition, (doc, _) => each.In(doc), static _ => IO.pure(Seq(Guid.Empty)), static _ => HostEvent.Empty<Unit>());

    internal static IO<ShownWidget> Follow<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Following following) where TState : notnull
        => Follow(definition, following.In,
            doc => new ObjectTarget.Selected(GripTargets.Owners).In(doc).Map(owners => owners.Filter(following.Owns).Map(static owner => owner.Id).Strict()),
            static doc => (DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.ObjectReplaced.In(doc).Signal()).PerTurn().Signal());

    private static IO<ShownWidget> Follow<TState>(WidgetDefinition<TState> definition, Func<RhinoDoc, Guid, WidgetSource<TState>.State> source,
        Func<RhinoDoc, IO<Seq<Guid>>> owners, Func<RhinoDoc, HostEvent<Unit>> changes) where TState : notnull
        => from children in IO.lift(static () => Ref(HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc =>
               from scope in IO.env
               let reconcile = (from seen in owners(doc)
                                let current = toHashSet(children.Value.Keys.Where(key => key.Document == doc.RuntimeSerialNumber).Select(static key => key.Owner))
                                let selected = toHashSet(seen)
                                from removed in toSeq(current - selected).IterM(id => Scopes.Clear(children, (doc.RuntimeSerialNumber, id)))
                                from added in seen.Filter(id => !current.Contains(id)).IterM(id =>
                                    Scopes.Replace(children, (doc.RuntimeSerialNumber, id), definition.Shown(source(doc, id))).Map(unit))
                                select unit).Scoped(Some(scope)).OnMainThread
               from cleared in Scopes.Released(IO.lift(() => toSeq(children.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber).Strict())
                   .Bind(keys => Calls.Each(keys.Map(key => Scopes.Clear(children, key))).Map(unit)))
               from watched in changes(doc).Within(_ => reconcile)
               from initial in reconcile
               select unit)
           from shown in Joined(children)
           select shown;

    private static IO<ShownWidget> Joined(Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> children)
        => from scope in IO.env
           from pictures in atomIO(HashMap<uint, CameraSample>())
           from watch in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let widgets = IO.lift(() => toSeq(children.Value.Values).Map(static owned => owned.Value).Strict())
           let observe = Scopes.Replace(watch, widgets.Bind(rows => {
               Seq<Atom<HashMap<uint, CameraSample>>> sources = rows.Map(static widget => widget.Pictures).Strict();
               IO<Unit> merge = pictures.SwapIO(_ => sources.Fold(HashMap<uint, CameraSample>(), static (all, source) => all + source.Value)).Map(unit);
               return Monoid.combine(sources.Map(static source => HostEvent.Of(source).Signal())).Within(_ => merge) >> merge;
           })).Scoped(Some(scope))
           from observed in HostEvent.Of(children).Within(_ => observe)
           from initial in observe
           select new ShownWidget(widgets.Bind(static rows => rows.MapM(static shown => shown.Bounds))
               .Map(static bounds => bounds.Fold(BoundingBox.Empty, BoundingBox.Union)), WidgetNeeds.None) {
               Pictures = pictures,
               Targets = widgets.Bind(static rows => rows.MapM(static shown => shown.Targets))
                   .Map(static targets => targets.Fold(HashMap<Key, Point3d>(), static (all, target) => all + target)),
               Painted = pipeline => widgets.Bind(rows => rows.IterM(shown => shown.Draw(pipeline))),
               Refreshed = widgets.Bind(static rows => rows.IterM(static shown => shown.Refresh())),
               IsAdopting = () => children.Value.Values.Any(static owned => !owned.Value.IsPresented),
           };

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
        }) | (widget.Output ? WidgetNeeds.Output : WidgetNeeds.None), (needs, row) => needs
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
                Primitive.Field or Primitive.Burst or Primitive.Inset => WidgetNeeds.Metal,
                _ => WidgetNeeds.None,
            })));
}
