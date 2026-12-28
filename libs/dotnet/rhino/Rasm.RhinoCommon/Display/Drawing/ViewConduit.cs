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

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ConduitBinding(RhinoDoc Document, params Seq<ViewportSet> Sets) {
    public bool Exclusive { get; init; }
}

public sealed record ViewConduit {
    private sealed record Ports(Seq<ViewportRef> Views) {
        internal HashMap<Guid, (uint View, Option<uint> Detail)> Bindings { get; } = toHashMap(Views.Map(static row =>
            (row.Id, (row.View.RuntimeSerialNumber, row.Detail.Map(static detail => detail.RuntimeSerialNumber)))));
    }

    public Option<ConduitBinding> Binding { get; init; }
    public ObjectScope Scope { get; init; } = new();
    public ActiveSpace Space { get; init; } = ActiveSpace.None;
    public bool InCaptures { get; init; } = true;
    public bool ZoomExtents { get; init; }
    public Option<(DisplayPipelineAttributes.LightingSchema Scheme, Seq<Light> Lights)> Lighting { get; init; }
    public Seq<Plane> ClippingPlanes { get; init; }
    public Option<Interval> DepthRange { get; init; }
    public Option<Atom<Seq<ObjectLook>>> Looks { get; init; }
    public Option<ViewSide> Side { get; init; }
    public Seq<ConduitContent> Contents { get; init; }

    public Seq<Action<CalculateBoundingBoxEventArgs>> CalculateBoundingBox { get; init; }
    public Seq<Action<CalculateBoundingBoxEventArgs>> CalculateBoundingBoxZoomExtents { get; init; }
    public Seq<Action<CullObjectEventArgs>> ObjectCulling { get; init; }
    public Seq<Action<FrameStartContext>> InitFrameBuffer { get; init; }
    public Seq<StageDrawing> PreDrawObjects { get; init; }
    public Seq<Action<DrawObjectEventArgs>> PreDrawObject { get; init; }
    public Seq<Action<DrawObjectEventArgs>> PostDrawObject { get; init; }
    public Seq<StageDrawing> PreDrawTransparentObjects { get; init; }
    public Seq<StageDrawing> PostDrawObjects { get; init; }
    public Seq<StageDrawing> DrawForeground { get; init; }
    public Seq<StageDrawing> DrawOverlay { get; init; }
    public Seq<FrameBufferReading> PostProcessFrameBuffer { get; init; }

    private bool Exclusive => Binding.Exists(static target => target.Exclusive);

    private ViewConduit Plain => this with { Lighting = None, ClippingPlanes = [], DepthRange = None };

    // --- [LIFECYCLE]

    public IO<Unit> Enable(Redraw redraw)
        => Exclusive && !InCaptures ? IO.fail<Unit>(Fault.Of(RhinoReason.Invalid, Binding))
            : Side.IsSome && !Native.Available ? IO.fail<Unit>(Native.Unavailable)
            : Binding.Match(Some: target => target.Document.Follow(Registered(redraw)), None: () => Scopes.Owned(Registered(redraw))).Map(unit).OnMainThread;

    private IO<Unit> Registered(Redraw redraw) => IO.env.Bind(scope => new Registration(this, redraw, scope).Open());

    private sealed class Registration(ViewConduit owner, Redraw redraw, EnvIO scope) {
        private readonly Ref<Option<Owned<Ports>>> _ports = Ref(Option<Owned<Ports>>.None);
        private readonly Ref<Option<Owned<Seq<rhino_handle>>>> _hosts = Ref(Option<Owned<Seq<rhino_handle>>>.None);
        private readonly Ref<Option<Owned<Seq<rhino_handle>>>> _styles = Ref(Option<Owned<Seq<rhino_handle>>>.None);

        internal IO<Unit> Open()
            => from contents in IO.lift(() => owner.Contents.Map(content => (Content: content, List: owner.Hosted(content))).Strict())
               from managed in new ConduitHandlers(owner, Contains, owner.Redrawn(redraw, unitIO))
                   .Registered(contents.Filter(static row => row.List.IsNone).Map(static row => row.Content).Strict())
               let plan = (Managed: managed, Lists: contents.Choose(static row => row.List).Strict())
               from released in Scopes.Released(Disabled(plan.Managed).OnMainThread)
               from configured in IO.lift(() => plan.Managed.Iter(conduit => {
                   conduit.SpaceFilter = owner.Space;
                   owner.Scope.ApplyTo(conduit);
               }))
               from split in owner.Side.Traverse(side => HostEvent.Of(side.Line).PerTurn().Within(_ => owner.Redrawn(redraw, Split(side)))).As()
               from bound in Refresh(plan)
               from observed in owner.Binding.Traverse(target => Changes(target.Document).PerTurn().Within(_ => Refresh(plan).Scoped(Some(scope)))).As()
               from styled in owner.Looks.Traverse(Watch).As()
               select unit;

        private bool Contains(Guid viewport, uint document, ActiveSpace space)
            => (owner.Space is ActiveSpace.None || owner.Space == space) && owner.Binding.ForAll(target => target.Document.RuntimeSerialNumber == document
                && _ports.Value.Exists(ports => ports.Value.Bindings.ContainsKey(viewport)));

        private IO<Unit> Watch(Atom<Seq<ObjectLook>> looks) {
            HostEvent<Unit> selection = owner.Binding.Match(
                Some: static target => DocumentEvents.SelectionChanged.In(target.Document).Signal(),
                None: static () => DocumentEvents.SelectionChanged.Signal());
            return (HostEvent.Of(looks).Signal() + selection.PerTurn()
                    .Choose(_ => Conversions.Present(looks.Value.Exists(static look => look.Scope.Selection is not SelectionFilter.Any && !look.Effects.IsEmpty), unit)))
                .Within(_ => _ports.Value.Traverse(active => owner.Redrawn(redraw, Style(active.Value)).Scoped(Some(scope))).As().Map(unit));
        }

        private IO<Unit> Refresh((Seq<DisplayConduit> Managed, Seq<rhino_handle> Lists) plan)
            => IO.lift(() => _ports.Value).Bind(prior =>
                Scopes.Owned(Resolve(owner.Binding, prior.IsSome)).Bind(next => prior.Exists(before => before.Value.Bindings == next.Value.Bindings)
                    ? next.Release
                    : owner.Redrawn(redraw, Apply(plan, next.Value)
                        .Ensuring(result => result.IsSucc ? unitIO
                            : prior.Traverse(before => Apply(plan, before.Value)).As().Map(unit).Ensuring(next.Release))
                        .Bind(_ => _ports.Exchange(_ => Some(next)))
                        .Bind(old => old.Traverse(static row => row.Release).As().Map(unit))))).Uninterrupted;

        private IO<Unit> Apply((Seq<DisplayConduit> Managed, Seq<rhino_handle> Lists) plan, Ports ports)
            => Scopes.Replace(_hosts, owner.Hosts(ports, plan.Lists)).Map(unit)
                >> Style(ports)
                >> Disabled(plan.Managed)
                >> IO.lift(() => plan.Managed.Iter(conduit => {
                    Action<RhinoViewport> bind = owner.Exclusive ? conduit.ExclusiveBind : conduit.Bind;
                    ports.Views.Iter(row => bind(row.Viewport));
                    conduit.Enabled = owner.Binding.IsNone || !ports.Views.IsEmpty;
                }));

        private IO<Unit> Style(Ports ports)
            => owner.Looks.Traverse(looks => Scopes.Replace(_styles,
                IO.lift(() => looks.Value.Filter(static look => !look.Effects.IsEmpty).Strict())
                    .Bind(active => owner.Attached(ports, active.IsEmpty ? [] : [(default, owner.Plain, active)])))).As().Map(unit);

        private unsafe IO<Unit> Split(ViewSide side)
            => IO.lift(() => (_hosts.Value.ToSeq() + _styles.Value.ToSeq()).Bind(static held => held.Value).Strict())
                .Bind(hosts => hosts.MapM(host => Native.Call<Unit>(side, (session, _) => {
                    rhino_view_side row = side.Row;
                    return HostNative.rhino_host_split(session, host, &row);
                }))).Map(unit);

        private static IO<Unit> Disabled(Seq<DisplayConduit> managed)
            => Calls.Each(managed.Map(static conduit => IO.lift(() => { conduit.Enabled = false; }).Ensuring(IO.lift(conduit.UnbindAll)))).Map(unit);
    }

    private IO<Unit> Redrawn(Redraw redraw, IO<Unit> change)
        => IO.lift(() => Binding.Match(Some: static target => Seq(target.Document), None: static () => Conversions.Rows(RhinoDoc.OpenDocuments())))
            .Bind(documents => documents.Fold(change, (body, document) => Commits.Drawn(document, redraw, body)));

    // --- [VIEWPORTS]

    private static IO<Ports> Resolve(Option<ConduitBinding> binding, bool refresh)
        => binding.ToSeq().Bind(static target => target.Sets
                .Bind(static set => set is Seq<ViewportTarget> targets ? targets.Map<ViewportSet>(static one => one) : Seq(set))
                .Map(set => (target.Document, Set: set)))
            .MapM(row => refresh
                ? Viewports.Resolve(row.Document, row.Set) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<ViewportRef>()))
                : Viewports.Resolve(row.Document, row.Set))
            .Map(static sets => new Ports(toSeq(sets.Flatten().DistinctBy(static row => row.Id)).Strict()));

    private static HostEvent<Unit> Changes(RhinoDoc doc)
        => Viewports.Changed(doc).Signal()
            + (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectDeleted.In(doc)
                + DocumentEvents.ObjectUndeleted.In(doc) + DocumentEvents.ObjectPurged.In(doc))
                .Choose(static args => Conversions.Present(args.TheObject is DetailViewObject, unit))
            + DocumentEvents.ObjectReplaced.In(doc)
                .Choose(args => Conversions.Present(doc.Objects.FindId(args.Added.Id) is DetailViewObject
                    || RhinoObject.FromRuntimeSerialNumber(args.Deleted.RuntimeSerialNumber) is DetailViewObject, unit));

    // --- [HOSTS]

    private Option<rhino_handle> Hosted(ConduitContent content)
        => Some(content.List()).Filter(list => list.pool is not 0 && (!Exclusive || (Contents.Count is 1
            && CalculateBoundingBox.IsEmpty && CalculateBoundingBoxZoomExtents.IsEmpty && ObjectCulling.IsEmpty && PreDrawObject.IsEmpty && PreDrawObjects.IsEmpty
            && PostDrawObjects.IsEmpty && DrawForeground.IsEmpty && DrawOverlay.IsEmpty && PostProcessFrameBuffer.IsEmpty)));

    private IO<Seq<rhino_handle>> Hosts(Ports ports, Seq<rhino_handle> lists)
        => Attached(ports, lists.IsEmpty
            ? Lighting.IsSome || !ClippingPlanes.IsEmpty || DepthRange.IsSome ? [(default, this, [])] : []
            : lists.Map((list, index) => (list, index is 0 ? this : Plain, Seq<ObjectLook>())));

    private IO<Seq<rhino_handle>> Attached(Ports ports, Seq<(rhino_handle List, ViewConduit Settings, Seq<ObjectLook> Looks)> hosts)
        => (hosts.IsEmpty || (Binding.IsSome && ports.Bindings.IsEmpty), Native.Available) switch {
            (true, _) => IO.pure(Seq<rhino_handle>()),
            (false, true) => hosts.MapM(host => Attached(host.List, host.Settings, host.Looks, toSeq(ports.Bindings.Keys))),
            (false, false) => IO.fail<Seq<rhino_handle>>(Fault.Of(RhinoReason.Unavailable, nameof(ViewConduit))),
        };

    private static unsafe IO<rhino_handle> Attached(rhino_handle list, ViewConduit settings, Seq<ObjectLook> looks, Seq<Guid> ports)
        => Native.Acquire((settings.Binding, ports), (session, attached) => {
            rhino_status Add(ReadOnlySpan<rhino_object_look> rows, nint lightsPointer) {
                fixed (Guid* viewports = ports.AsSpan())
                fixed (Plane* cuts = settings.ClippingPlanes.AsSpan())
                fixed (Interval* depth = settings.DepthRange.ToSeq().AsSpan())
                fixed (rhino_view_side* side = settings.Side.Map(static held => held.Row).ToSeq().AsSpan())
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
                                clipping_count = (nuint)settings.ClippingPlanes.Count,
                                depth = depth,
                                side = side,
                                lights = (void*)lightsPointer,
                                lighting = settings.Lighting.Map(static value => value.Scheme).IfNone(default(DisplayPipelineAttributes.LightingSchema)),
                                document = Conversions.Unset(settings.Binding.Map(static target => target.Document.RuntimeSerialNumber)),
                                space = settings.Space,
                                flags = (settings.Exclusive && list.pool is not 0 ? rhino_conduit_flags.exclusive : rhino_conduit_flags.none)
                                    | (settings.ZoomExtents ? rhino_conduit_flags.extents : rhino_conduit_flags.none)
                                    | (settings.InCaptures ? rhino_conduit_flags.none : rhino_conduit_flags.live_only),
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
}
