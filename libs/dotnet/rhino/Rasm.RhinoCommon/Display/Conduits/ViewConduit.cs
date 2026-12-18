using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ConduitBinding {
    public sealed record Everywhere : ConduitBinding;
    public sealed record Bound(RhinoDoc Document, Seq<ViewportSet> Sets, bool Exclusive = false) : ConduitBinding;
}

public sealed record ConduitLighting(DisplayPipelineAttributes.LightingSchema Scheme, Seq<Light> Lights);

public sealed record ViewConduit(params Seq<ConduitChannel> Channels) {
    public ConduitBinding Binding { get; init; } = new ConduitBinding.Everywhere();
    public ObjectScope Scope { get; init; } = new();
    public ActiveSpace Space { get; init; } = ActiveSpace.None;
    public bool Extents { get; init; }
    public Option<ConduitLighting> Lighting { get; init; }
    public Seq<Plane> Clipping { get; init; }
    public Option<Interval> Depth { get; init; }
    public Option<Atom<Seq<ObjectLook>>> Looks { get; init; }

    private ViewConduit Plain => this with { Lighting = None, Clipping = [], Depth = None };

    // --- [ENABLE]

    public IO<Unit> Enable(Redraw redraw)
        => Scopes.Owned(
            from scope in IO.env
            from ports in atomIO(Seq<Guid>())
            from hosts in IO.lift(static () => Ref(Option<Owned<Seq<rhino_handle>>>.None))
            from styles in IO.lift(static () => Ref(Option<Owned<Seq<rhino_handle>>>.None))
            let contains = Shows(ports)
            let shows = fun((RhinoViewport viewport) => contains(viewport.Id, viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u,
                viewport.ViewportType is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace))
            let repaint = Redrawn(redraw, unitIO)
            let lists = toSeq(Channels.OfType<ConduitChannel.Widget>()).Map(static widget => widget.Shown).Strict()
            from valid in IO.lift(Fault.Unless(lists.ForAll(static list => list.Handle.pool != 0), RhinoReason.Unavailable, typeof(ShownWidget)))
            from made in Channels.MapM(channel => channel.Hosted(Scope, contains, shows, repaint))
            let managed = made.Flatten().Map(Filtered).Strict()
            from released in Scopes.Released(IO.lift(() => managed.Iter(static conduit => conduit.Enabled = false)).OnMainThread)
            let styled = Looks.Traverse(looks => Scopes.Replace(styles, Styled(looks, ports))).As().Map(unit)
            let restyled = Redrawn(redraw, styled).Scoped(Some(scope))
            let install = fun((Seq<(Guid Id, RhinoViewport Viewport)> rows) => Redrawn(redraw,
                Rebound(managed, lists, ports, hosts, rows) >> styled).Scoped(Some(scope)))
            from bound in Binding switch {
                ConduitBinding.Everywhere => install([]),
                ConduitBinding.Bound target => Resolved(target).Bind(install).Bracket()
                    >> Changed(target.Document).Within(_ => Resolved(target).Bind(rows =>
                        toHashSet(ports.Value) == toHashSet(rows.Map(static row => row.Id)) ? unitIO : install(rows)).Bracket()),
            }
            from watched in Looks.Traverse(looks =>
                HostEvent.Of(looks).Within(_ => restyled)
                >> Selection.PerTurn().Signal().Within(_ => when(looks.Value.Exists(static look =>
                    look.Scope.Selection is not SelectionFilter.Any && !look.Effects.IsEmpty), restyled).As())).As()
            select unit).Map(unit).OnMainThread;

    // --- [VIEWPORTS]

    private Func<Guid, uint, ActiveSpace, bool> Shows(Atom<Seq<Guid>> ports) {
        bool InSpace(ActiveSpace space) => Space is ActiveSpace.None || Space == space;

        return Binding switch {
            ConduitBinding.Everywhere => (_, _, space) => InSpace(space),
            ConduitBinding.Bound { Document.RuntimeSerialNumber: var serial } => (viewport, document, space) =>
                InSpace(space) && document == serial && ports.Value.Exists(port => port == viewport),
        };
    }

    private HostEvent<Unit> Selection
        => Binding switch {
            ConduitBinding.Everywhere => DocumentEvents.SelectionChanged.Signal(),
            ConduitBinding.Bound target => DocumentEvents.SelectionChanged.In(target.Document).Signal(),
        };

    private static IO<Seq<(Guid Id, RhinoViewport Viewport)>> Resolved(ConduitBinding.Bound bound)
        => bound.Sets.MapM(set => Viewports.Resolve(bound.Document, set))
            .Map(static sets => toSeq(sets.Flatten().Map(static row => (row.Viewport.Id, row.Viewport)).DistinctBy(static row => row.Id)).Strict());

    private static HostEvent<Unit> Changed(RhinoDoc document)
        => (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
            .Documented(static args => Conversions.Serial(args.View.Document))
            .In(document)
            .Signal()
            + Viewports.Changed(document).Signal();

    // --- [MANAGED]

    private DisplayConduit Filtered(DisplayConduit conduit) {
        (conduit.GeometryFilter, conduit.SpaceFilter) = (Scope.Geometry, Space);
        conduit.SetSelectionFilter(Scope.Selection is SelectionFilter.Selected or SelectionFilter.SelectedIncludingSubobjects,
            checkSubObjects: Scope.Selection is SelectionFilter.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(Scope.Objects);
        return conduit;
    }

    private IO<Unit> Rebound(
        Seq<DisplayConduit> managed, Seq<ShownWidget> lists, Atom<Seq<Guid>> ports, Ref<Option<Owned<Seq<rhino_handle>>>> hosts,
        Seq<(Guid Id, RhinoViewport Viewport)> rows) {
        Seq<Guid> prior = ports.Value;
        Seq<Guid> resolved = rows.Map(static row => row.Id).Strict();
        IO<Unit> replace = Scopes.Replace(hosts, Hosted(lists, resolved)).Map(unit);
        return from native in hosts.Value.Filter(_ => prior.Count == resolved.Count && !prior.IsEmpty).Match(
                   Some: held => Rebind(held.Value, toSeq(prior.Except(resolved)).Zip(toSeq(resolved.Except(prior))))
                       .Catch(error => replace.MapFail(failed => Error.Many(Seq(error, failed)))).As(),
                   None: () => replace)
               from bound in IO.lift(() => managed.Iter(conduit => {
                   conduit.Enabled = false;
                   conduit.UnbindAll();
                   Action<RhinoViewport> bind = Binding is ConduitBinding.Bound { Exclusive: true } ? conduit.ExclusiveBind : conduit.Bind;
                   rows.Iter(row => bind(row.Viewport));
                   conduit.Enabled = Binding is ConduitBinding.Everywhere || !rows.IsEmpty;
               }))
               from marked in ports.SwapIO(_ => resolved)
               select unit;
    }

    // --- [NATIVE]

    private unsafe IO<Unit> Rebind(Seq<rhino_handle> handles, Seq<(Guid First, Guid Second)> moved)
        => handles.Bind(handle => moved.Map(pair => (Handle: handle, From: pair.First, To: pair.Second)))
            .MapM(row => Native.Call<Unit>(this, (session, _) => HostNative.rhino_host_rebind(session, row.Handle, row.From, row.To)))
            .Map(static _ => unit);

    private IO<Seq<rhino_handle>> Hosted(Seq<ShownWidget> widgets, Seq<Guid> ports)
        => (widgets, Lighting.IsSome || !Clipping.IsEmpty || Depth.IsSome) switch {
            ( { IsEmpty: true }, false) => IO.pure(Seq<rhino_handle>()),
            ( { IsEmpty: true }, true) => Attached(ports, [(None, this, [])]),
            (var lists, _) => Attached(ports, lists.Map((list, index) => (Some(list), index is 0 ? this : Plain, Seq<ObjectLook>()))),
        };

    private IO<Seq<rhino_handle>> Styled(Atom<Seq<ObjectLook>> looks, Atom<Seq<Guid>> ports)
        => IO.lift(() => (Looks: looks.Value.Filter(static look => !look.Effects.IsEmpty).Strict(), Ports: ports.Value))
            .Bind(held => Attached(held.Ports, held.Looks.IsEmpty ? [] : [(None, Plain, held.Looks)]));

    private IO<Seq<rhino_handle>> Attached(Seq<Guid> ports, Seq<(Option<ShownWidget> List, ViewConduit Settings, Seq<ObjectLook> Looks)> hosts)
        => (hosts.IsEmpty || (Binding is ConduitBinding.Bound && ports.IsEmpty), Native.Available) switch {
            (true, _) => IO.pure(Seq<rhino_handle>()),
            (false, true) => hosts.MapM(host => Attached(host.List, host.Settings, host.Looks, ports)),
            (false, false) => IO.fail<Seq<rhino_handle>>(Fault.Of(RhinoReason.Unavailable, nameof(ViewConduit))),
        };

    private static unsafe IO<rhino_handle> Attached(Option<ShownWidget> list, ViewConduit settings, Seq<ObjectLook> looks, Seq<Guid> ports)
        => Native.Acquire((settings.Binding, ports), (session, attached) => ObjectLook.Rows(looks, rows => {
            (uint document, bool exclusive) = settings.Binding switch {
                ConduitBinding.Everywhere => (0u, false),
                ConduitBinding.Bound bound => (bound.Document.RuntimeSerialNumber, bound.Exclusive),
            };
            using SimpleArrayGeometryPointer? lights = settings.Lighting.Map(static value => new SimpleArrayGeometryPointer(value.Lights)).ValueUnsafe();
            fixed (Guid* viewports = ports.AsSpan())
            fixed (Plane* cuts = settings.Clipping.AsSpan())
            fixed (Interval* depth = settings.Depth.ToSeq().AsSpan())
            fixed (rhino_object_look* entries = rows) {
                rhino_host host = new() {
                    kind = rhino_host_kind.conduit,
                    data = new() {
                        conduit = new() {
                            viewports = viewports,
                            viewport_count = (nuint)ports.Count,
                            looks = entries,
                            look_count = (nuint)rows.Length,
                            clipping = cuts,
                            clipping_count = (nuint)settings.Clipping.Count,
                            depth = depth,
                            lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
                            lighting = settings.Lighting.Map(static value => value.Scheme).IfNone(default(DisplayPipelineAttributes.LightingSchema)),
                            document = document,
                            space = settings.Space,
                            flags = (exclusive && list.IsSome ? rhino_conduit_flags.exclusive : rhino_conduit_flags.none)
                                | (settings.Extents ? rhino_conduit_flags.extents : rhino_conduit_flags.none),
                        },
                    },
                };
                rhino_status status = HostNative.rhino_host_add(session, list.Map(static shown => shown.Handle).IfNone(default(rhino_handle)), &host, attached);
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
