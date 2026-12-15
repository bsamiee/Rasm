using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ConduitBinding {
    public sealed record Everywhere : ConduitBinding;
    public sealed record Bound(RhinoDoc Document, IterableNE<ViewportSet> Sets, bool Exclusive = false) : ConduitBinding;
}

public sealed record ConduitLighting(DisplayPipelineAttributes.LightingSchema Scheme, Seq<Light> Lights);

public sealed record Conduit(params Seq<ConduitChannel> Channels) {
    public ConduitBinding Binding { get; init; } = new ConduitBinding.Everywhere();
    public ObjectScope Scope { get; init; } = new();
    public ActiveSpace Space { get; init; } = ActiveSpace.None;
    public bool Extents { get; init; }
    public Option<ConduitLighting> Lighting { get; init; }
    public Seq<Plane> Clipping { get; init; }
    public Option<Interval> Depth { get; init; }
    public Option<Atom<Seq<ObjectLook>>> Looks { get; init; }

    private Conduit Plain => this with { Lighting = None, Clipping = [], Depth = None };

    // --- [ENABLE]

    public IO<Unit> Enable(Redraw redraw)
        => from scope in IO.env
           from ports in atomIO(Seq<Guid>())
           from hosts in IO.lift(static () => Ref(Option<Owned<Seq<rasm_rhino_handle>>>.None))
           from styles in IO.lift(static () => Ref(Option<Owned<Seq<rasm_rhino_handle>>>.None))
           from made in Channels.MapM(channel => channel.Hosted(Scope, Shows(ports), Redrawn(redraw, unitIO))).Map(static held => held.Flatten().Strict())
           let managed = made.Choose(static host => host switch {
               ChannelHost.Managed { Conduit: var conduit } => Some(conduit),
               ChannelHost.Raised => Option<DisplayConduit>.None,
           }).Map(Filtered).Strict()
           from raised in made.Choose(static host => host switch {
               ChannelHost.Raised { Subscribed: var subscribed } => Some(subscribed),
               ChannelHost.Managed => Option<IO<Unit>>.None,
           }).MapM(static subscribed => subscribed)
           from released in Products.Released(() => managed.Iter(static conduit => conduit.Enabled = false))
           let styled = Looks.Traverse(looks => Products.Replace(styles, Styled(looks, ports))).As().Map(static _ => unit)
           let restyled = Redrawn(redraw, styled).Scoped(Some(scope))
           let refresh = Redrawn(redraw, Rebound(managed, ports, hosts) >> styled).Scoped(Some(scope))
           from watched in Binding switch {
               ConduitBinding.Everywhere => unitIO,
               ConduitBinding.Bound bound => Changed(bound.Document).Within(_ => Resolved(bound)
                   .Map(resolved => !toHashSet(ports.Value).SetEquals(resolved.Map(static port => port.Id)))
                   .Bracket()
                   .OnMainThread
                   .Bind(moved => when(moved, refresh).As())),
           }
           from looked in Looks.Traverse(looks =>
               HostEvent.Of(looks).Within(_ => restyled)
               >> Selected.Within(_ => when(looks.Value.Exists(static look => look.Scope.Selection is not SelectionScope.Any && !look.Effects.IsEmpty), restyled).As())).As()
           from installed in refresh
           select unit;

    // --- [VIEWPORTS]

    private bool Holds(RhinoViewport viewport)
        => Space is ActiveSpace.None || Space == (viewport.ViewportType is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace);

    private Func<RhinoViewport, bool> Shows(Atom<Seq<Guid>> ports)
        => Binding switch {
            ConduitBinding.Everywhere => Holds,
            ConduitBinding.Bound { Document.RuntimeSerialNumber: var serial } => viewport =>
                ports.Value.Exists(port => port == viewport.Id) && viewport.ParentView?.Document?.RuntimeSerialNumber == serial && Holds(viewport),
        };

    private static IO<Seq<(Guid Id, RhinoViewport Viewport)>> Resolved(ConduitBinding.Bound bound)
        => toSeq(bound.Sets).MapM(set => Viewports.Resolve(bound.Document, set))
            .Map(static sets => toSeq(sets.Flatten().Map(static row => (row.Viewport.Id, row.Viewport)).DistinctBy(static row => row.Id)).Strict());

    private static HostEvent<Unit> Changed(RhinoDoc document)
        => (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler)
                + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler))
            .Documented(static args => Conversions.Serial(args.View.Document))
            .In(document)
            .Signal
            + Viewports.DetailChanged.In(document).Signal;

    private HostEvent<Unit> Selected
        => (Binding switch {
            ConduitBinding.Everywhere => DocumentEvents.SelectionChanged,
            ConduitBinding.Bound { Document: var document } => DocumentEvents.SelectionChanged.In(document),
        }).PerTurn.Signal;

    // --- [MANAGED]

    private DisplayConduit Filtered(DisplayConduit conduit) {
        conduit.GeometryFilter = Scope.Geometry;
        conduit.SpaceFilter = Space;
        conduit.SetSelectionFilter(Scope.Selection is SelectionScope.Selected or SelectionScope.SelectedIncludingSubobjects,
            checkSubObjects: Scope.Selection is SelectionScope.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(Scope.Objects);
        return conduit;
    }

    private IO<Unit> Rebound(Seq<DisplayConduit> managed, Atom<Seq<Guid>> ports, Ref<Option<Owned<Seq<rasm_rhino_handle>>>> hosts)
        => Binding switch {
            ConduitBinding.Everywhere => Products.Replace(hosts, Hosted([])) >> IO.lift(() => managed.Iter(static conduit => conduit.Enabled = true)),
            ConduitBinding.Bound bound =>
                from prior in IO.lift(() => ports.Value)
                from resolved in Resolved(bound)
                    .Bind(rows => IO.lift(() => managed.Iter(conduit => BindAll(conduit, bound.Exclusive, rows))).Map(_ => rows.Map(static row => row.Id).Strict()))
                    .Bracket()
                from marked in ports.SwapIO(_ => resolved)
                from native in (prior.Count == resolved.Count && !prior.IsEmpty, hosts.Value) switch {
                    (true, { IsSome: true } held) => Rebind(held.Map(static owned => owned.Value).IfNone([]), prior.Zip(resolved)
                        .Filter(static pair => pair.First != pair.Second)
                        .Map(static pair => (From: pair.First, To: pair.Second))),
                    _ => Products.Replace(hosts, Hosted(resolved)).Map(static _ => unit),
                }
                select unit,
        };

    private static Unit BindAll(DisplayConduit conduit, bool exclusive, Seq<(Guid Id, RhinoViewport Viewport)> ports) {
        Action<RhinoViewport> bind = exclusive ? conduit.ExclusiveBind : conduit.Bind;
        conduit.Enabled = false;
        conduit.UnbindAll();
        ports.Iter(port => bind(port.Viewport));
        conduit.Enabled = !ports.IsEmpty;
        return unit;
    }

    // --- [NATIVE]

    private unsafe IO<Unit> Rebind(Seq<rasm_rhino_handle> handles, Seq<(Guid From, Guid To)> moved)
        => handles.Bind(handle => moved.Map(pair => (Handle: handle, pair.From, pair.To)))
            .MapM(row => Native.Call<Unit>(this, (session, _) => HostNative.rasm_rhino_host_rebind(session, row.Handle, row.From, row.To)))
            .Map(static _ => unit);

    private IO<Seq<rasm_rhino_handle>> Hosted(Seq<Guid> ports)
        => (Channels.Choose(static channel => channel.Listed), Lighting.IsSome || !Clipping.IsEmpty || Depth.IsSome) switch {
            ( { IsEmpty: true }, false) => IO.pure(Seq<rasm_rhino_handle>()),
            ( { IsEmpty: true }, true) => Attached(ports, [(None, this, [])]),
            (var lists, _) => Attached(ports, lists.Map((list, index) => (Some(list), index is 0 ? this : Plain, Seq<ObjectLook>()))),
        };

    private IO<Seq<rasm_rhino_handle>> Styled(Atom<Seq<ObjectLook>> looks, Atom<Seq<Guid>> ports)
        => IO.lift(() => (Looks: looks.Value.Strict(), Ports: ports.Value))
            .Bind(held => Attached(held.Ports, held.Looks.IsEmpty ? [] : [(None, Plain, held.Looks)]));

    private IO<Seq<rasm_rhino_handle>> Attached(Seq<Guid> ports, Seq<(Option<ShownWidget> List, Conduit Settings, Seq<ObjectLook> Looks)> hosts)
        => (hosts.IsEmpty || (Binding is ConduitBinding.Bound && ports.IsEmpty), Native.Available) switch {
            (true, _) => IO.pure(Seq<rasm_rhino_handle>()),
            (false, true) => hosts.MapM(host => Attached(host.List, host.Settings, host.Looks, ports)),
            (false, false) => IO.fail<Seq<rasm_rhino_handle>>(Fault.Of(RhinoReason.Unavailable, nameof(Conduit))),
        };

    private static unsafe IO<rasm_rhino_handle> Attached(Option<ShownWidget> list, Conduit settings, Seq<ObjectLook> looks, Seq<Guid> ports)
        => Native.Acquire((settings.Binding, ports), (session, attached) => ObjectLook.Rows(looks, (rows, count) => {
            (uint document, bool exclusive) = settings.Binding switch {
                ConduitBinding.Everywhere => (0u, false),
                ConduitBinding.Bound bound => (bound.Document.RuntimeSerialNumber, bound.Exclusive),
            };
            using SimpleArrayGeometryPointer? lights = settings.Lighting.Map(static value => new SimpleArrayGeometryPointer(value.Lights)).ValueUnsafe();
            Interval range = settings.Depth.IfNone(Interval.Unset);
            fixed (Guid* viewports = ports.AsSpan())
            fixed (Plane* cuts = settings.Clipping.AsSpan()) {
                rasm_rhino_host host = new() {
                    kind = rasm_rhino_host_kind.conduit,
                    data = new() {
                        conduit = new() {
                            viewports = viewports,
                            viewport_count = (nuint)ports.Count,
                            looks = (rasm_rhino_object_look*)rows,
                            look_count = count,
                            clipping = cuts,
                            clipping_count = (nuint)settings.Clipping.Count,
                            depth = settings.Depth.IsSome ? &range : null,
                            lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
                            lighting = settings.Lighting.Map(static value => value.Scheme).IfNone(default(DisplayPipelineAttributes.LightingSchema)),
                            document = document,
                            space = settings.Space,
                            flags = (exclusive && list.IsSome ? rasm_rhino_conduit_flags.exclusive : rasm_rhino_conduit_flags.none)
                                | (settings.Extents ? rasm_rhino_conduit_flags.extents : rasm_rhino_conduit_flags.none),
                        },
                    },
                };
                rasm_rhino_status status = HostNative.rasm_rhino_host_add(session, list.Map(static shown => shown.Handle).IfNone(default(rasm_rhino_handle)), &host, attached);
                GC.KeepAlive(settings);
                return status;
            }
        }));

    // --- [REDRAWS]

    private IO<Unit> Redrawn(Redraw redraw, IO<Unit> change)
        => IO.lift(() => Binding switch {
            ConduitBinding.Everywhere => Conversions.Rows(RhinoDoc.OpenDocuments()),
            ConduitBinding.Bound { Document: var document } => Seq(document),
        })
            .Bind(documents => documents.Fold(change, (body, document) => Commits.Drawn(document, redraw, body)));
}
