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
    private readonly record struct ViewportKey(uint Document, Guid Id, ViewportType Kind) {
        public ActiveSpace Space => Kind is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace;

        public static ViewportKey Of(RhinoViewport viewport, Option<uint> docSerial = default)
            => new(docSerial.IfNone(() => viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u), viewport.Id, viewport.ViewportType);
    }

    private sealed class PortSet {
        private Seq<ViewportKey> _current = [];

        public Seq<ViewportKey> Current => Volatile.Read(ref _current);

        public void Set(Seq<ViewportKey> next) => Interlocked.Exchange(ref _current, next);
    }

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

    public IO<Unit> Enable(Redraw redraw) {
        bool InSpace(ActiveSpace space) => Space is ActiveSpace.None || Space == space;

        return Scopes.Owned(
            from scope in IO.env
            from ports in IO.lift(static () => new PortSet())
            from closed in IO.lift(static () => Ref(false))
            from hosts in IO.lift(static () => Ref(Option<Owned<Seq<rhino_handle>>>.None))
            from styles in IO.lift(static () => Ref(Option<Owned<Seq<rhino_handle>>>.None))
            let exclusive = Binding is ConduitBinding.Bound { Exclusive: true }
            let contains = Binding switch {
                ConduitBinding.Everywhere => (Func<Guid, uint, ActiveSpace, bool>)((_, _, space) => InSpace(space)),
                ConduitBinding.Bound { Document.RuntimeSerialNumber: var serial } => (viewport, document, space) =>
                    InSpace(space) && document == serial && ports.Current.Exists(port => port.Document == document && port.Id == viewport && port.Space == space),
            }
            let shows = Binding switch {
                ConduitBinding.Everywhere => (Func<RhinoViewport, Option<uint>, bool>)((viewport, _) => InSpace(ViewportKey.Of(viewport).Space)),
                ConduitBinding.Bound { Document.RuntimeSerialNumber: var serial } => (viewport, docSerial) => {
                    ViewportKey key = ViewportKey.Of(viewport, docSerial);
                    return InSpace(key.Space) && key.Document == serial && ports.Current.Exists(port => port == key);
                },
            }
            let repaint = when(IO.lift(() => !closed.Value), Redrawn(redraw, unitIO)).As()
            let lists = toSeq(Channels.OfType<ConduitChannel.Widget>()).Map(static widget => widget.Shown).Strict()
            from valid in IO.lift(Fault.Unless(lists.ForAll(static list => list.Handle.pool != 0), RhinoReason.Unavailable, typeof(ShownWidget)))
            from made in ConduitChannel.CompileAll(Channels, Scope, exclusive, Extents, contains, shows, repaint)
            let objectIds = (Guid[])[.. Scope.Objects]
            let managed = made.Map(conduit => {
                conduit.SpaceFilter = Space;
                Scope.ApplyTo(conduit, objectIds);
                return conduit;
            }).Strict()
            from released in Scopes.Released(IO.lift(() => managed.Iter(static conduit => {
                conduit.Enabled = false;
                conduit.UnbindAll();
            })).OnMainThread)
            let styled = Looks.Traverse(looks => Scopes.Replace(styles, Styled(looks, ports.Current.Map(static key => key.Id).Strict()))).As().Map(unit)
            let restyled = when(IO.lift(() => !closed.Value), Redrawn(redraw, styled)).As().Scoped(Some(scope))
            let install = fun((Seq<(ViewportKey Key, RhinoViewport Viewport)> rows) => when(IO.lift(() => !closed.Value), Redrawn(redraw,
                IO.lift(() => ports.Current).Bind(prior => {
                    Seq<ViewportKey> resolved = rows.Map(static row => row.Key).Strict();
                    Seq<Guid> priorIds = prior.Map(static key => key.Id).Strict();
                    Seq<Guid> resolvedIds = resolved.Map(static key => key.Id).Strict();
                    Seq<(Guid First, Guid Second)> moved = toSeq(priorIds.Except(resolvedIds)).Zip(toSeq(resolvedIds.Except(priorIds))).Strict();
                    bool sameCount = priorIds.Count == resolvedIds.Count && !priorIds.IsEmpty && !moved.IsEmpty;
                    IO<Unit> replaceHosts = Scopes.Replace(hosts, (lists, Lighting.IsSome || !Clipping.IsEmpty || Depth.IsSome) switch {
                        ( { IsEmpty: true }, false) => IO.pure(Seq<rhino_handle>()),
                        ( { IsEmpty: true }, true) => Attached(resolvedIds, [(None, this, [])]),
                        (var widgets, _) => Attached(resolvedIds, widgets.Map((list, index) => (Some(list), index is 0 ? this : Plain, Seq<ObjectLook>()))),
                    }).Map(unit);
                    IO<Unit> replaceStyles = Looks.Traverse(looks => Scopes.Replace(styles, Styled(looks, resolvedIds))).As().Map(unit);
                    return from native in hosts.Value.Filter(_ => sameCount).Match(
                               Some: held => Rebind(held.Value, moved)
                                   .Catch(error => replaceHosts.MapFail(failed => Error.Many(Seq(error, failed)))).As(),
                               None: () => replaceHosts)
                           from nativeStyles in styles.Value.Filter(_ => sameCount && Looks.IsSome).Match(
                               Some: held => Rebind(held.Value, moved)
                                   .Catch(error => replaceStyles.MapFail(failed => Error.Many(Seq(error, failed)))).As(),
                               None: () => replaceStyles)
                           from updated in IO.lift(() => {
                               managed.Iter(conduit => {
                                   conduit.Enabled = false;
                                   conduit.UnbindAll();
                                   Action<RhinoViewport> bind = exclusive ? conduit.ExclusiveBind : conduit.Bind;
                                   rows.Iter(row => bind(row.Viewport));
                                   conduit.Enabled = Binding is ConduitBinding.Everywhere || !rows.IsEmpty;
                               });
                               ports.Set(resolved);
                           })
                           select unit;
                }))).As().Scoped(Some(scope)))
            from bound in Binding switch {
                ConduitBinding.Everywhere => install([]),
                ConduitBinding.Bound target => Resolved(target, tolerateMissing: false).Bind(install).Bracket()
                    >> ((HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
                        .Documented(static args => Conversions.Serial(args.View.Document))
                        .In(target.Document)
                        .Signal()
                        + Viewports.Changed(target.Document).Signal()
                        + (DocumentEvents.ObjectAdded.WithHeadless(HeadlessSources.All).In(target.Document)
                            + DocumentEvents.ObjectDeleted.WithHeadless(HeadlessSources.All).In(target.Document)
                            + DocumentEvents.ObjectUndeleted.WithHeadless(HeadlessSources.All).In(target.Document)
                            + DocumentEvents.ObjectPurged.WithHeadless(HeadlessSources.All).In(target.Document))
                            .Choose(static args => Conversions.Present(args.TheObject is DetailViewObject, unit))
                        + DocumentEvents.ObjectReplaced.WithHeadless(HeadlessSources.All).In(target.Document)
                            .Choose(args => Conversions.Present(
                                target.Document.Objects.FindId(args.Added.Id) is DetailViewObject
                                || ports.Current.Exists(static port => port.Kind is ViewportType.DetailViewport), unit)))
                        .Within(_ => when(IO.lift(() => !closed.Value),
                            Resolved(target, tolerateMissing: true).Bind(rows =>
                                toHashSet(ports.Current) == toHashSet(rows.Map(static row => row.Key)) ? unitIO : install(rows)).Bracket()).As())
                    >> DocumentEvents.Closing.WithHeadless(HeadlessSources.All).In(target.Document).Within(_ =>
                        (closed.Exchange(static _ => true)
                            >> IO.lift(() => {
                                managed.Iter(static conduit => {
                                    conduit.Enabled = false;
                                    conduit.UnbindAll();
                                });
                                ports.Set([]);
                            })
                            >> Scopes.Clear(styles)
                            >> Scopes.Clear(hosts)).Scoped(Some(scope)).Uninterrupted),
            }
            let selection = Binding switch {
                ConduitBinding.Everywhere => DocumentEvents.SelectionChanged.Signal(),
                ConduitBinding.Bound target => DocumentEvents.SelectionChanged.In(target.Document).Signal(),
            }
            from watched in Looks.Traverse(looks =>
                HostEvent.Of(looks).Within(_ => restyled)
                >> selection.PerTurn().Signal().Within(_ => when(IO.lift(() => !closed.Value
                    && looks.Value.Exists(static look => look.Scope.Selection is not SelectionFilter.Any && !look.Effects.IsEmpty)), restyled).As())).As()
            select unit).Map(unit).OnMainThread;
    }

    // --- [VIEWPORTS]

    private static IO<Seq<(ViewportKey Key, RhinoViewport Viewport)>> Resolved(ConduitBinding.Bound bound, bool tolerateMissing) {
        uint serial = bound.Document.RuntimeSerialNumber;
        return bound.Sets
            .MapM(set => tolerateMissing
                ? Viewports.Resolve(bound.Document, set) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<ViewportRef>()))
                : Viewports.Resolve(bound.Document, set))
            .Map(sets => toSeq(sets.Flatten()
                .Map(row => (Key: ViewportKey.Of(row.Viewport, Some(serial)), row.Viewport))
                .DistinctBy(static row => row.Key)).Strict());
    }

    // --- [NATIVE]

    private unsafe IO<Unit> Rebind(Seq<rhino_handle> handles, Seq<(Guid First, Guid Second)> moved)
        => handles.Bind(handle => moved.Map(pair => (Handle: handle, From: pair.First, To: pair.Second)))
            .MapM(row => Native.Call<Unit>(this, (session, _) => HostNative.rhino_host_rebind(session, row.Handle, row.From, row.To)))
            .Map(static _ => unit);

    private IO<Seq<rhino_handle>> Styled(Atom<Seq<ObjectLook>> looks, Seq<Guid> ports)
        => IO.lift(() => {
            Seq<ObjectLook> active = looks.Value.Filter(static look => !look.Effects.IsEmpty).Strict();
            return active.Traverse(static look => look.Validate()).As().Map(_ => active);
        }).Bind(active => Attached(ports, active.IsEmpty ? [] : [(None, Plain, active)]));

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
            rhino_status Add(nint lightsPointer) {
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
                                lights = (void*)lightsPointer,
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
            }
            return settings.Lighting.Match(
                Some: value => {
                    using SimpleArrayGeometryPointer lights = new(value.Lights);
                    return Add(lights.ConstPointer());
                },
                None: () => Add(nint.Zero));
        }));

    // --- [REDRAWS]

    private IO<Unit> Redrawn(Redraw redraw, IO<Unit> change)
        => IO.lift(() => Binding switch {
            ConduitBinding.Everywhere => Conversions.Rows(RhinoDoc.OpenDocuments()),
            ConduitBinding.Bound { Document: var document } => Seq(document),
        })
            .Bind(documents => documents.Fold(change, (body, document) => Commits.Drawn(document, redraw, body)));
}
