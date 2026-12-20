using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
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

    // --- [LIFETIME]

    public IO<Unit> Enable(Redraw redraw)
        => Scopes.Owned(IO.env.Bind(scope => new Registration(this, redraw, scope).Open()))
            .Bind(active => Binding switch {
                ConduitBinding.Everywhere => unitIO,
                ConduitBinding.Bound target => DocumentEvents.Closing.WithHeadless(HeadlessSources.All).In(target.Document)
                    .Within(_ => active.Release).Scoped(Some(active.Scope))
                    .Ensuring(result => result.IsFail ? active.Release : unitIO),
            }).OnMainThread;

    private sealed class Registration(ViewConduit owner, Redraw redraw, EnvIO scope) {
        private readonly Ref<Option<Owned<Ports>>> _ports = Ref(Option<Owned<Ports>>.None);
        private readonly Ref<Option<Owned<Seq<rhino_handle>>>> _hosts = Ref(Option<Owned<Seq<rhino_handle>>>.None);
        private readonly Ref<Option<Owned<Seq<rhino_handle>>>> _styles = Ref(Option<Owned<Seq<rhino_handle>>>.None);

        internal IO<Unit> Open()
            => from plan in ConduitChannel.Compile(owner, Contains, owner.Redrawn(redraw, unitIO))
               from released in Scopes.Released(Disabled(plan.Managed).OnMainThread)
               from configured in IO.lift(() => plan.Managed.Iter(conduit => {
                   conduit.SpaceFilter = owner.Space;
                   owner.Scope.ApplyTo(conduit);
               }))
               from bound in Refresh(plan)
               from observed in owner.Binding switch {
                   ConduitBinding.Everywhere => unitIO,
                   ConduitBinding.Bound target => Changes(target.Document).PerTurn().Within(_ => Refresh(plan).Scoped(Some(scope))),
               }
               from styled in owner.Looks.Traverse(Watch).As()
               select unit;

        private bool Contains(Guid viewport, uint document, ActiveSpace space)
            => (owner.Space is ActiveSpace.None || owner.Space == space) && (owner.Binding is ConduitBinding.Everywhere
                || owner.Binding is ConduitBinding.Bound target && target.Document.RuntimeSerialNumber == document
                    && _ports.Value.Exists(ports => ports.Value.Bindings.ContainsKey(viewport)));

        private IO<Unit> Watch(Atom<Seq<ObjectLook>> looks) {
            HostEvent<Unit> selection = owner.Binding switch {
                ConduitBinding.Everywhere => DocumentEvents.SelectionChanged.Signal(),
                ConduitBinding.Bound target => DocumentEvents.SelectionChanged.In(target.Document).Signal(),
            };
            return (HostEvent.Of(looks).Signal() + selection.PerTurn()
                    .Choose(_ => Conversions.Present(looks.Value.Exists(static look => look.Scope.Selection is not SelectionFilter.Any && !look.Effects.IsEmpty), unit)))
                .Within(_ => _ports.Value.Traverse(active => owner.Redrawn(redraw, Style(active.Value, [])).Scoped(Some(scope))).As().Map(unit));
        }

        private IO<Unit> Refresh((Seq<DisplayConduit> Managed, Seq<rhino_handle> Lists) plan)
            => IO.lift(() => _ports.Value).Bind(prior =>
                Scopes.Owned(Resolve(owner.Binding, prior.IsSome)).Bind(next => prior.Exists(before => before.Value.Bindings == next.Value.Bindings)
                    ? next.Release
                    : owner.Redrawn(redraw, Apply(plan, next.Value, prior.Map(static row => row.Value))
                        .Ensuring(result => result.IsSucc ? unitIO
                            : prior.Traverse(before => Apply(plan, before.Value, None)).As().Map(unit).Ensuring(next.Release))
                        .Bind(_ => _ports.Exchange(_ => Some(next)))
                        .Bind(old => old.Traverse(static row => row.Release).As().Map(unit))))).Uninterrupted;

        private IO<Unit> Apply((Seq<DisplayConduit> Managed, Seq<rhino_handle> Lists) plan, Ports ports, Option<Ports> prior) {
            Seq<(Guid From, Guid To)> moved = prior.Filter(before => before.Bindings.Count == ports.Bindings.Count)
                .Map(before => before.Except(ports).Zip(ports.Except(before)).Strict()).IfNone([]);
            return Update(_hosts, moved, owner.Hosts(ports, plan.Lists))
                >> Style(ports, moved)
                >> Disabled(plan.Managed)
                >> IO.lift(() => plan.Managed.Iter(conduit => {
                    Action<RhinoViewport> bind = owner.Binding is ConduitBinding.Bound { Exclusive: true } ? conduit.ExclusiveBind : conduit.Bind;
                    ports.Views.Iter(row => bind(row.Viewport));
                    conduit.Enabled = owner.Binding is ConduitBinding.Everywhere || !ports.Views.IsEmpty;
                }));
        }

        private IO<Unit> Style(Ports ports, Seq<(Guid From, Guid To)> moved)
            => owner.Looks.Traverse(looks => Update(_styles, moved,
                IO.lift(() => looks.Value.Filter(static look => !look.Effects.IsEmpty).Strict())
                    .Bind(active => owner.Attached(ports, active.IsEmpty ? [] : [(default, owner.Plain, active)])))).As().Map(unit);

        private static IO<Unit> Disabled(Seq<DisplayConduit> managed)
            => Calls.Each(managed.Map(static conduit => IO.lift(() => { conduit.Enabled = false; }).Ensuring(IO.lift(conduit.UnbindAll)))).Map(unit);

        private static unsafe IO<Unit> Update(Ref<Option<Owned<Seq<rhino_handle>>>> slot, Seq<(Guid From, Guid To)> moved, IO<Seq<rhino_handle>> attach) {
            IO<Unit> replace = Scopes.Replace(slot, attach).Map(unit);
            return slot.Value.Filter(_ => !moved.IsEmpty).Match(
                Some: active => active.Value.IterM(handle => moved.IterM(pair =>
                        Native.Call<Unit>(pair, (session, _) => HostNative.rhino_host_rebind(session, handle, pair.From, pair.To))))
                    | @catch(error => replace.MapFail(failed => Error.Many(Seq(error, failed)))),
                None: () => replace);
        }
    }

    // --- [VIEWPORTS]

    private sealed record Ports(Seq<ViewportRef> Views) {
        internal HashMap<Guid, (uint View, Option<uint> Detail)> Bindings { get; } = toHashMap(Views.Map(static row =>
            (row.Id, (row.View.RuntimeSerialNumber, row.Detail.Map(static detail => detail.RuntimeSerialNumber)))));

        internal Seq<Guid> Except(Ports other) => toSeq(Bindings.Keys).Filter(id => !other.Bindings.ContainsKey(id));
    }

    private static IO<Ports> Resolve(ConduitBinding binding, bool refresh)
        => binding switch {
            ConduitBinding.Everywhere => IO.pure(new Ports([])),
            ConduitBinding.Bound bound => bound.Sets
                .Bind(static set => set is ViewportSet.Many many ? many.Targets.Map<ViewportSet>(static target => new ViewportSet.One(target)) : Seq(set))
                .MapM(set => refresh
                    ? Viewports.Resolve(bound.Document, set) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<ViewportRef>()))
                    : Viewports.Resolve(bound.Document, set))
                .Map(static sets => new Ports(toSeq(sets.Flatten().DistinctBy(static row => row.Id)).Strict())),
        };

    private static HostEvent<Unit> Changes(RhinoDoc doc)
        => Viewports.Changed(doc).Signal()
            + (DocumentEvents.ObjectAdded.WithHeadless().In(doc) + DocumentEvents.ObjectDeleted.WithHeadless().In(doc)
                + DocumentEvents.ObjectUndeleted.WithHeadless().In(doc) + DocumentEvents.ObjectPurged.WithHeadless().In(doc))
                .Choose(static args => Conversions.Present(args.TheObject is DetailViewObject, unit))
            + DocumentEvents.ObjectReplaced.WithHeadless().In(doc)
                .Choose(args => Conversions.Present(doc.Objects.FindId(args.Added.Id) is DetailViewObject
                    || RhinoObject.FromRuntimeSerialNumber(args.Deleted.RuntimeSerialNumber) is DetailViewObject, unit));

    // --- [NATIVE]

    private IO<Seq<rhino_handle>> Hosts(Ports ports, Seq<rhino_handle> lists)
        => Attached(ports, lists.IsEmpty
            ? Lighting.IsSome || !Clipping.IsEmpty || Depth.IsSome ? [(default, this, [])] : []
            : lists.Map((list, index) => (list, index is 0 ? this : Plain, Seq<ObjectLook>())));

    private IO<Seq<rhino_handle>> Attached(Ports ports, Seq<(rhino_handle List, ViewConduit Settings, Seq<ObjectLook> Looks)> hosts)
        => (hosts.IsEmpty || Binding is ConduitBinding.Bound && ports.Bindings.IsEmpty, Native.Available) switch {
            (true, _) => IO.pure(Seq<rhino_handle>()),
            (false, true) => hosts.MapM(host => Attached(host.List, host.Settings, host.Looks, toSeq(ports.Bindings.Keys))),
            (false, false) => IO.fail<Seq<rhino_handle>>(Fault.Of(RhinoReason.Unavailable, nameof(ViewConduit))),
        };

    private static unsafe IO<rhino_handle> Attached(rhino_handle list, ViewConduit settings, Seq<ObjectLook> looks, Seq<Guid> ports)
        => Native.Acquire((settings.Binding, ports), (session, attached) => {
            (uint document, bool exclusive) = settings.Binding switch {
                ConduitBinding.Everywhere => (0u, false),
                ConduitBinding.Bound bound => (bound.Document.RuntimeSerialNumber, bound.Exclusive),
            };
            rhino_status Add(ReadOnlySpan<rhino_object_look> rows, nint lightsPointer) {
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
                                flags = (exclusive && list.pool is not 0 ? rhino_conduit_flags.exclusive : rhino_conduit_flags.none)
                                    | (settings.Extents ? rhino_conduit_flags.extents : rhino_conduit_flags.none),
                            },
                        },
                    };
                    rhino_status status = HostNative.rhino_host_add(session, list, &host, attached);
                    GC.KeepAlive(settings);
                    return status;
                }
            }

            return settings.Lighting.Match(
                Some: value => {
                    using SimpleArrayGeometryPointer lights = new(value.Lights);
                    return ObjectLook.Rows(looks, rows => Add(rows, lights.ConstPointer()));
                },
                None: () => ObjectLook.Rows(looks, rows => Add(rows, nint.Zero)));
        });

    // --- [REDRAWS]

    private IO<Unit> Redrawn(Redraw redraw, IO<Unit> change)
        => IO.lift(() => Binding switch {
            ConduitBinding.Everywhere => Conversions.Rows(RhinoDoc.OpenDocuments()),
            ConduitBinding.Bound { Document: var document } => Seq(document),
        })
            .Bind(documents => documents.Fold(change, (body, document) => Commits.Drawn(document, redraw, body)));
}
