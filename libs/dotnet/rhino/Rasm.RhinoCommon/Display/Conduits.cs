using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;
using SuperLinq;

namespace Rasm.RhinoCommon.Display;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ConduitChannel {

    // --- [STATE]

    private ConduitChannel() { }

    internal Func<ConduitDefinition, Func<RhinoViewport, bool>?, IO<Option<DisplayConduit>>> Attach { get; private init; } = static (_, _) => IO.pure(Option<DisplayConduit>.None);

    internal ShownWidget? Widget { get; private init; }

    // --- [CONDUITS]

    public static ConduitChannel BoundingBox(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) => Conduit(_ => new BoundingBoxConduit(box));

    public static ConduitChannel ZoomExtents(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) => Conduit(_ => new ZoomExtentsConduit(box));

    public static ConduitChannel Culling(Func<CullObjectEventArgs, bool> culled)
        => Conduit(definition => new CullingConduit(definition.Scope.Selection is ObjectSelection.Unselected ? args => definition.Scope.AcceptsSelection(args.RhinoObject) && culled(args) : culled));

    public static ConduitChannel PreDrawObjects(Action<DrawEventArgs> draw) => Conduit(_ => new PreDrawObjectsConduit(draw));

    public static ConduitChannel PreDrawObject(Func<DrawObjectEventArgs, bool> drawn)
        => Conduit(definition => new PreDrawObjectConduit(definition.Scope.Selection is ObjectSelection.Unselected ? args => !definition.Scope.AcceptsSelection(args.RhinoObject) || drawn(args) : drawn));

    public static ConduitChannel PostDrawObjects(Action<DrawEventArgs> draw) => Conduit(_ => new PostDrawObjectsConduit(draw));

    public static ConduitChannel Foreground(Action<DrawEventArgs> draw) => Conduit(_ => new ForegroundConduit(draw));

    public static ConduitChannel Overlay(Action<DrawEventArgs> draw) => Conduit(_ => new OverlayConduit(draw));

    public static ConduitChannel FrameBuffer(Action<Size, ReadOnlySpan<byte>> read) => Conduit(_ => new FrameBufferConduit(read));

    // --- [EVENTS]

    public static ConduitChannel PreDrawTransparentObjects(Action<DrawEventArgs> draw)
        => new() {
            Attach = (_, shows) => Event(static h => DisplayPipeline.PreDrawTransparentObjects += h, static h => DisplayPipeline.PreDrawTransparentObjects -= h,
                shows is null ? draw : args => Conversions.Present(shows(args.Viewport), args).Iter(draw)),
        };

    public static ConduitChannel PostDrawObject(Action<DrawObjectEventArgs> draw)
        => new() {
            Attach = (definition, shows) => {
                FrozenSet<Guid> ids = definition.Scope.Objects.ToFrozenSet();
                Action<DrawObjectEventArgs> scoped = definition.Scope == new ObjectScope() ? draw : args => Conversions.Present(args.RhinoObject is not { } drawn || definition.Scope.Holds(drawn, ids), args).Iter(draw);
                return shows is null ? Drawn(scoped) : Filtered(new FrameScope(shows));

                IO<Option<DisplayConduit>> Filtered(FrameScope frame) => Event<DrawEventArgs>(static h => DisplayPipeline.PreDrawObjects += h, static h => DisplayPipeline.PreDrawObjects -= h, frame.Open)
                            .Bind(_ => Drawn(args => Conversions.Present(frame.Shows(args.Viewport), args).Iter(scoped)));
            },
        };

    private static IO<Option<DisplayConduit>> Drawn(Action<DrawObjectEventArgs> draw)
        => Event(static h => DisplayPipeline.PostDrawObject += h, static h => DisplayPipeline.PostDrawObject -= h, draw);

    public static ConduitChannel InitFrameBuffer(Action<InitFrameBufferEventArgs> draw)
        => new() { Attach = (_, _) => Event(static h => DisplayPipeline.InitFrameBuffer += h, static h => DisplayPipeline.InitFrameBuffer -= h, draw) };

    private static ConduitChannel Conduit(Func<ConduitDefinition, DisplayConduit> made) => new() { Attach = (definition, _) => IO.lift(() => Some(made(definition))) };

    private static IO<Option<DisplayConduit>> Event<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Action<TArgs> draw)
        => use(() => {
            EventHandler<TArgs> handler = (_, args) => draw(args);
            add(handler);
            return handler;
        }, remove).Map(static _ => Option<DisplayConduit>.None);

    // --- [LISTS]

    [SupportedOSPlatform("macos")]
    public static ConduitChannel List(ShownWidget shown) => new() { Widget = shown };
}

public sealed record ObjectScope {
    public ObjectType Geometry { get; init; } = ObjectType.AnyObject;
    public ObjectSelection Selection { get; init; }
    public Seq<Guid> Objects { get; init; }

    internal bool Holds(RhinoObject obj, FrozenSet<Guid> ids)
        => (Geometry is ObjectType.AnyObject || (obj.ObjectType & Geometry) is not ObjectType.None)
        && AcceptsSelection(obj)
        && (ids.Count is 0 || ids.Contains(obj.Id));

    internal bool AcceptsSelection(RhinoObject obj)
        => Selection switch {
            ObjectSelection.Any => true,
            ObjectSelection.Selected => obj.IsSelected(checkSubObjects: false) is not 0,
            ObjectSelection.SelectedIncludingSubobjects => obj.IsSelected(checkSubObjects: true) is not 0,
            ObjectSelection.Unselected => obj.IsSelected(checkSubObjects: true) is 0,
        };
}

public enum ObjectSelection {
    Any = (int)rasm_rhino_selection_scope.any,
    Selected = (int)rasm_rhino_selection_scope.selected,
    SelectedIncludingSubobjects = (int)rasm_rhino_selection_scope.selected_including_subobjects,
    Unselected = (int)rasm_rhino_selection_scope.unselected,
}

public sealed record ObjectLook(ObjectScope Scope, Seq<LookEffect> Effects);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record LookEffect {
    public sealed record Tinted(Color Color) : LookEffect;
    public sealed record Faded(Color Toward, float Amount) : LookEffect;
    public sealed record Dithered(float Amount) : LookEffect;
    public sealed record Hatched(float Strength, float WidthInPixels) : LookEffect;
    public sealed record Edged(Color Edge, Color Silhouette) : LookEffect;
    public sealed record Placed(Transform Motion) : LookEffect;
    public sealed record Hidden : LookEffect;
}

[RegularUnion]
public abstract partial record ConduitBinding {
    public sealed record Everywhere : ConduitBinding;

    public sealed record Bound(RhinoDoc Document, IterableNE<ViewportSet> Sets, bool Exclusive) : ConduitBinding;

    internal IO<Seq<RhinoDoc>> Documents
        => IO.lift(() => Switch(everywhere: static _ => Conversions.Rows(RhinoDoc.OpenDocuments()), bound: static bound => Seq(bound.Document)));
}

public sealed record ConduitDefinition(Seq<ConduitChannel> Channels) {
    public ConduitBinding Binding { get; init; } = new ConduitBinding.Everywhere();
    public ObjectScope Scope { get; init; } = new();
    public ActiveSpace Space { get; init; } = ActiveSpace.None;
    public bool Extents { get; init; }
    public Option<(Seq<Light> Lights, DisplayPipelineAttributes.LightingSchema Scheme)> Lighting { get; init; }
    public Seq<Plane> Clipping { get; init; }
    public Option<Interval> Depth { get; init; }
    public Option<Atom<Seq<ObjectLook>>> Looks { get; init; }

    internal bool Holds(RhinoViewport viewport)
        => Space is ActiveSpace.None || Space == (viewport.ViewportType is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FrameScope(Func<RhinoViewport, bool> shows) {
    private (Guid Viewport, bool Shown) _drawing;

    public void Open(DrawEventArgs args) => _drawing = (args.Viewport.Id, shows(args.Viewport));

    public bool Shows(RhinoViewport viewport) {
        Guid id = viewport.Id;
        _drawing = _drawing.Viewport == id ? _drawing : (id, shows(viewport));
        return _drawing.Shown;
    }
}

file sealed class BoundingBoxConduit(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => box(e).Iter(e.IncludeBoundingBox);
}

file sealed class ZoomExtentsConduit(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) : DisplayConduit {
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => box(e).Iter(e.IncludeBoundingBox);
}

file sealed class CullingConduit(Func<CullObjectEventArgs, bool> culled) : DisplayConduit {
    protected override void ObjectCulling(CullObjectEventArgs e) => e.CullObject |= culled(e);
}

file sealed class PreDrawObjectsConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void PreDrawObjects(DrawEventArgs e) => draw(e);
}

file sealed class PreDrawObjectConduit(Func<DrawObjectEventArgs, bool> drawn) : DisplayConduit {
    protected override void PreDrawObject(DrawObjectEventArgs e) => e.DrawObject &= drawn(e);
}

file sealed class PostDrawObjectsConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void PostDrawObjects(DrawEventArgs e) => draw(e);
}

file sealed class ForegroundConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void DrawForeground(DrawEventArgs e) => draw(e);
}

file sealed class OverlayConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void DrawOverlay(DrawEventArgs e) => draw(e);
}

file sealed class FrameBufferConduit(Action<Size, ReadOnlySpan<byte>> read) : DisplayConduit {
    private byte[] _frame = [];

    protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) {
        Size size = e.FrameBufferSize;
        int stride = size.Width * 4;
        int length = stride * size.Height;
        _frame = length > _frame.Length ? GC.AllocateUninitializedArray<byte>(length, pinned: true) : _frame;
        Conversions.Present(length > 0 && e.TryCopyFrameBuffer(Marshal.UnsafeAddrOfPinnedArrayElement(_frame, 0), stride, length), size)
            .Iter(copied => read(copied, _frame.AsSpan(0, length)));
    }

    protected override void OnEnable(bool enable) => _frame = enable ? _frame : [];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Conduits {
    public static IO<Unit> Enable(ConduitDefinition definition, RedrawPolicy redraw)
        => from scope in IO.env
           from shown in IO.lift(static () => Atom(FrozenSet<Guid>.Empty))
           from hosts in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from styles in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from made in definition.Channels.MapM(channel => channel.Attach(definition, Shows(definition, shown)))
           let conduits = made.Somes().Map(conduit => Filtered(conduit, definition)).Strict()
           from released in Products.Released(() => conduits.Iter(static conduit => conduit.Enabled = false))
           let styled = definition.Looks.Traverse(looks => Products.Replace(styles, Styled(definition, looks, shown))).As().Map(unit)
           let restyled = Redrawn(definition.Binding, redraw, styled).Scoped(scope)
           let refresh = Redrawn(definition.Binding, redraw, Rebound(definition, conduits, shown, hosts) >> styled).Scoped(scope)
           from watched in definition.Binding.Switch(
               (Refresh: refresh, Shown: shown),
               everywhere: static (_, _) => IO.pure(unit),
               bound: static (held, bound) => ViewsChanged(bound.Document).Attach(_ => Resolved(bound)
                   .Map(ports => !held.Shown.Value.SetEquals(ports.Map(static port => port.Id))).Bracket().OnUiThread()
                   .Bind(moved => when(moved, held.Refresh).As())))
           from changed in definition.Looks.Traverse(looks =>
               Subscriptions.Changed(looks).Attach(_ => restyled)
               >> SelectionChanged(definition.Binding).Attach(_ =>
                   when(looks.Value.Exists(static look => look.Scope.Selection is not ObjectSelection.Any && !look.Effects.IsEmpty), restyled).As())).As()
           from installed in refresh
           select unit;

    private static HostEvent<Unit> ViewsChanged(RhinoDoc document)
        => Subscriptions.Merged(
            Subscriptions.Merged(
                    Subscriptions.On<ViewEventArgs>(static h => RhinoView.Create += h, static h => RhinoView.Create -= h),
                    Subscriptions.On<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h),
                    Subscriptions.On<ViewEventArgs>(static h => RhinoView.SetActive += h, static h => RhinoView.SetActive -= h),
                    Subscriptions.On<ViewEventArgs>(static h => RhinoView.Rename += h, static h => RhinoView.Rename -= h))
                .Documents(static args => args.View.Document).In(document.RuntimeSerialNumber).Signal,
            Viewports.s_activeDetailChanged.In(document.RuntimeSerialNumber).Signal);

    private static HostEvent<Unit> SelectionChanged(ConduitBinding binding)
        => Subscriptions.Merged(
            Subscriptions.Merged(
                    Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h),
                    Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                .Choose(static args => Conversions.Serial(args.Document)),
            Subscriptions.On<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document)))
            .Choose(serial => binding.Switch(
                serial,
                everywhere: static (raised, _) => Some(raised),
                bound: static (raised, bound) => Conversions.Present(raised == bound.Document.RuntimeSerialNumber, raised)))
            .Coalesced(static _ => unit, static _ => unit)
            .Signal;

    private static Func<RhinoViewport, bool>? Shows(ConduitDefinition definition, Atom<FrozenSet<Guid>> shown)
        => definition.Binding.Switch<(ConduitDefinition Definition, Atom<FrozenSet<Guid>> Shown), Func<RhinoViewport, bool>?>(
            (definition, shown),
            everywhere: static (state, _) => state.Definition.Space is ActiveSpace.None ? null : state.Definition.Holds,
            bound: static (state, bound) => {
                uint serial = bound.Document.RuntimeSerialNumber;
                return viewport => state.Shown.Value.Contains(viewport.Id) && viewport.ParentView?.Document?.RuntimeSerialNumber == serial && state.Definition.Holds(viewport);
            });

    private static DisplayConduit Filtered(DisplayConduit conduit, ConduitDefinition definition) {
        conduit.GeometryFilter = definition.Scope.Geometry;
        conduit.SpaceFilter = definition.Space;
        conduit.SetSelectionFilter(definition.Scope.Selection is ObjectSelection.Selected or ObjectSelection.SelectedIncludingSubobjects,
            checkSubObjects: definition.Scope.Selection is ObjectSelection.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(definition.Scope.Objects);
        return conduit;
    }

    private static IO<Unit> Rebound(ConduitDefinition definition, Seq<DisplayConduit> conduits, Atom<FrozenSet<Guid>> shown, Ref<Option<Owned<Unit>>> hosts)
        => definition.Binding.Switch(
            (Definition: definition, Conduits: conduits, Shown: shown, Hosts: hosts),
            everywhere: static (state, _) =>
                from hosted in Products.Replace(state.Hosts, Hosted(state.Definition, []))
                from opened in IO.lift(() => state.Conduits.Iter(static conduit => conduit.Enabled = true))
                select unit,
            bound: static (state, bound) => {
                Action<DisplayConduit, RhinoViewport> bind = bound.Exclusive
                    ? static (conduit, viewport) => conduit.ExclusiveBind(viewport)
                    : static (conduit, viewport) => conduit.Bind(viewport);
                return Products.Replace(state.Hosts,
                    from ports in Resolved(bound)
                    let ids = ports.Map(static row => row.Id).Strict()
                    from native in Hosted(state.Definition, ids)
                    from marked in state.Shown.SwapIO(_ => ids.ToFrozenSet())
                    from rebound in IO.lift(() => state.Conduits.Iter(conduit => {
                        conduit.Enabled = false;
                        conduit.UnbindAll();
                        ports.Iter(row => bind(conduit, row.Viewport));
                        conduit.Enabled = !ids.IsEmpty;
                    }))
                    select unit);
            });

    private static IO<Seq<(Guid Id, RhinoViewport Viewport)>> Resolved(ConduitBinding.Bound bound)
        => toSeq(bound.Sets).MapM(set => Viewports.Resolve(bound.Document, set))
            .Map(static sets => toSeq(sets.Flatten().Map(static row => (row.Viewport.Id, row.Viewport)).DistinctBy(static row => row.Id)).Strict());

    // --- [NATIVE]

    private static IO<Unit> Hosted(ConduitDefinition definition, Seq<Guid> ports)
        => definition.Channels.Choose(static channel => Optional(channel.Widget)).Map(static list => (ShownWidget?)list).Strict() switch {
            { IsEmpty: true } when definition.Lighting.IsSome || !definition.Clipping.IsEmpty || definition.Depth.IsSome => Attached(definition, ports, [(null, definition, [])]),
            var lists => Attached(definition, ports, lists.Map((list, index) => (list, index is 0 ? definition : Plain(definition), Seq<ObjectLook>()))),
        };

    private static IO<Unit> Styled(ConduitDefinition definition, Atom<Seq<ObjectLook>> looks, Atom<FrozenSet<Guid>> shown)
        => IO.lift(() => (Looks: looks.Value.Strict(), Ports: toSeq(shown.Value.Items).Strict()))
            .Bind(held => Attached(definition, held.Ports, held.Looks.IsEmpty ? [] : [(null, Plain(definition), held.Looks)]));

    private static ConduitDefinition Plain(ConduitDefinition definition) => definition with { Lighting = None, Clipping = [], Depth = None };

    private static IO<Unit> Attached(ConduitDefinition definition, Seq<Guid> ports, Seq<(ShownWidget? List, ConduitDefinition Settings, Seq<ObjectLook> Looks)> hosts)
        => hosts.IsEmpty || (definition.Binding is ConduitBinding.Bound && ports.IsEmpty) ? unitIO
            : OperatingSystem.IsMacOS() ? hosts.MapM(host => Attached(host.List, host.Settings, host.Looks, ports)).Map(unit)
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(ConduitDefinition)));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<rasm_rhino_handle> Attached(ShownWidget? list, ConduitDefinition settings, Seq<ObjectLook> looks, Seq<Guid> ports)
        => Native.Acquire((settings.Binding, ports), (session, attached) => {
            (uint document, bool exclusive) = settings.Binding.Switch(everywhere: static _ => (0u, false), bound: static bound => (bound.Document.RuntimeSerialNumber, bound.Exclusive));
            using SimpleArrayGeometryPointer? lights = settings.Lighting.Map(static value => new SimpleArrayGeometryPointer(value.Lights)).ValueUnsafe();
            Interval range = settings.Depth.IfNone(default(Interval));
            Guid[] objects = [.. looks.Bind(static look => look.Scope.Objects)];
            rasm_rhino_look_effect[] effects = [.. looks.Bind(static look => look.Effects).Map(Effect)];
            fixed (Guid* viewports = ports.AsSpan(), ids = objects)
            fixed (Plane* cuts = settings.Clipping.AsSpan())
            fixed (rasm_rhino_look_effect* entries = effects) {
                (nint firstObject, nint firstEffect) = ((nint)ids, (nint)entries);
                rasm_rhino_object_look[] rules = [.. looks.Zip(
                    SuperEnumerable.Scan(looks, (Object: 0, Effect: 0), static (at, look) => (at.Object + look.Scope.Objects.Count, at.Effect + look.Effects.Count)),
                    (look, at) => new rasm_rhino_object_look {
                        scope = new() {
                            objects = (Guid*)firstObject + at.Object, count = (nuint)look.Scope.Objects.Count,
                            geometry = look.Scope.Geometry, selection = (rasm_rhino_selection_scope)look.Scope.Selection,
                        },
                        effects = (rasm_rhino_look_effect*)firstEffect + at.Effect,
                        effect_count = (nuint)look.Effects.Count,
                    })];
                fixed (rasm_rhino_object_look* rows = rules) {
                    rasm_rhino_status status = Hosts.Add(session, list?.Handle ?? default, rasm_rhino_host_kind.conduit, new() {
                        conduit = new() {
                            viewports = viewports, viewport_count = (nuint)ports.Count,
                            looks = rows, look_count = (nuint)rules.Length,
                            clipping = cuts, clipping_count = (nuint)settings.Clipping.Count,
                            depth = settings.Depth.IsSome ? &range : null,
                            lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
                            lighting = settings.Lighting.Map(static value => value.Scheme).IfNone(default(DisplayPipelineAttributes.LightingSchema)),
                            document = document,
                            space = settings.Space,
                            flags = (exclusive && list is not null ? rasm_rhino_conduit_flags.exclusive : default)
                                | (settings.Extents ? rasm_rhino_conduit_flags.extents : default),
                        },
                    }, attached);
                    GC.KeepAlive(settings);
                    return status;
                }
            }
        });

    private static rasm_rhino_look_effect Effect(LookEffect effect)
        => effect.Switch<rasm_rhino_look_effect>(
            tinted: static held => new() { kind = rasm_rhino_look_kind.tinted, data = new() { tint = Native.Argb(held.Color) } },
            faded: static held => new() { kind = rasm_rhino_look_kind.faded, data = new() { fade = new() { toward = Native.Argb(held.Toward), amount = held.Amount } } },
            dithered: static held => new() { kind = rasm_rhino_look_kind.dithered, data = new() { dither = held.Amount } },
            hatched: static held => new() { kind = rasm_rhino_look_kind.hatched, data = new() { hatch = new() { strength = held.Strength, width = held.WidthInPixels } } },
            edged: static held => new() { kind = rasm_rhino_look_kind.edged, data = new() { edges = new() { edge = Native.Argb(held.Edge), silhouette = Native.Argb(held.Silhouette) } } },
            placed: static held => new() { kind = rasm_rhino_look_kind.placed, data = new() { pose = held.Motion } },
            hidden: static _ => new() { kind = rasm_rhino_look_kind.hidden });

    private static IO<Unit> Redrawn(ConduitBinding binding, RedrawPolicy redraw, IO<Unit> change)
        => binding.Documents.Bind(docs => docs.Fold(change, (body, doc) => Commits.WithinRedraw(doc, redraw, body)));
}
