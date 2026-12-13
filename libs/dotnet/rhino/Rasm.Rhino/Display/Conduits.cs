using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Rhino.Document;
using Rasm.Rhino.Viewport;
using Rasm.Rhino.Widgets;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Display;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ConduitChannel {

    // --- [STATE]

    private ConduitChannel() { }

    internal Func<ConduitDefinition, Func<RhinoViewport, bool>, IO<Option<DisplayConduit>>> Attach { get; private init; } = static (_, _) => IO.pure(Option<DisplayConduit>.None);

    internal ShownWidget? Widget { get; private init; }

    // --- [CONDUITS]

    public static ConduitChannel BoundingBox(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) => Conduit(() => new BoundingBoxConduit(box));

    public static ConduitChannel ZoomExtents(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) => Conduit(() => new ZoomExtentsConduit(box));

    public static ConduitChannel Culling(Func<CullObjectEventArgs, bool> culled) => new() {
        Attach = (definition, _) => IO.lift(() => Some<DisplayConduit>(new CullingConduit(args => definition.Scope.AcceptsSelection(args.RhinoObject) && culled(args)))),
    };

    public static ConduitChannel PreDrawObjects(Action<DrawEventArgs> draw) => Conduit(() => new PreDrawObjectsConduit(draw));

    public static ConduitChannel PreDrawObject(Func<DrawObjectEventArgs, bool> drawn) => new() {
        Attach = (definition, _) => IO.lift(() => Some<DisplayConduit>(new PreDrawObjectConduit(args => !definition.Scope.AcceptsSelection(args.RhinoObject) || drawn(args)))),
    };

    public static ConduitChannel PostDrawObjects(Action<DrawEventArgs> draw) => Conduit(() => new PostDrawObjectsConduit(draw));

    public static ConduitChannel Foreground(Action<DrawEventArgs> draw) => Conduit(() => new ForegroundConduit(draw));

    public static ConduitChannel Overlay(Action<DrawEventArgs> draw) => Conduit(() => new OverlayConduit(draw));

    public static ConduitChannel FrameBuffer(Action<Size, ReadOnlySpan<byte>> read) => Conduit(() => new FrameBufferConduit(read));

    // --- [EVENTS]

    public static ConduitChannel PreDrawTransparentObjects(Action<DrawEventArgs> draw)
        => Event(static h => DisplayPipeline.PreDrawTransparentObjects += h, static h => DisplayPipeline.PreDrawTransparentObjects -= h, static args => args.Viewport, static _ => null, draw);

    public static ConduitChannel PostDrawObject(Action<DrawObjectEventArgs> draw)
        => Event(static h => DisplayPipeline.PostDrawObject += h, static h => DisplayPipeline.PostDrawObject -= h, static args => args.Viewport, static args => args.RhinoObject, draw);

    public static ConduitChannel InitFrameBuffer(Action<InitFrameBufferEventArgs> draw)
        => Event(static h => DisplayPipeline.InitFrameBuffer += h, static h => DisplayPipeline.InitFrameBuffer -= h, static _ => null, static _ => null, draw);

    private static ConduitChannel Conduit(Func<DisplayConduit> made) => new() { Attach = (_, _) => IO.lift(() => Some(made())) };

    private static ConduitChannel Event<TArgs>(
        Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Func<TArgs, RhinoViewport?> viewport, Func<TArgs, RhinoObject?> drawn, Action<TArgs> draw)
        => new() {
            Attach = (definition, shows) => use(() => {
                HashSet<Guid> ids = toHashSet(definition.Scope.Objects);
                EventHandler<TArgs> handler = (_, args) => {
                    _ = (viewport(args) is not { } port || (shows(port) && definition.Holds(port))) && (drawn(args) is not { } obj || definition.Scope.Holds(obj, ids))
                        ? Delivered(draw, args)
                        : unit;
                };
                add(handler);
                return handler;
            }, remove).Map(static _ => Option<DisplayConduit>.None),
        };

    private static Unit Delivered<TArgs>(Action<TArgs> draw, TArgs args) {
        draw(args);
        return unit;
    }

    // --- [LISTS]

    [SupportedOSPlatform("macos")]
    public static ConduitChannel List(ShownWidget shown) => new() { Widget = shown };
}

public sealed record ObjectScope {
    public ObjectType Geometry { get; init; } = ObjectType.AnyObject;
    public ObjectSelection Selection { get; init; }
    public Seq<Guid> Objects { get; init; }

    internal bool Holds(RhinoObject obj, HashSet<Guid> ids)
        => (Geometry is ObjectType.AnyObject || (obj.ObjectType & Geometry) is not ObjectType.None)
        && AcceptsSelection(obj)
        && (ids.IsEmpty || ids.Contains(obj.Id));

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
        if (length > _frame.Length)
            _frame = GC.AllocateUninitializedArray<byte>(length, pinned: true);
        if (length > 0 && e.TryCopyFrameBuffer(Marshal.UnsafeAddrOfPinnedArrayElement(_frame, 0), stride, length))
            read(size, _frame.AsSpan(0, length));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Conduits {
    public static IO<Unit> Enable(ConduitDefinition definition, RedrawPolicy redraw)
        => from scope in IO.env
           from shown in IO.lift(static () => Atom(HashSet<Guid>()))
           from slots in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from made in definition.Channels.TraverseM(channel => channel.Attach(definition, viewport => Shows(definition.Binding, shown.Value, viewport))).As()
           let conduits = made.Somes().Map(conduit => Filtered(conduit, definition)).Strict()
           from released in Products.Released(() => conduits.Iter(static conduit => conduit.Enabled = false))
           let refresh = Redrawn(definition.Binding, redraw, Rebound(definition, conduits, shown, slots)).Scoped(scope)
           from watched in definition.Binding.Switch(
               refresh,
               everywhere: static (_, _) => IO.pure(unit),
               bound: static (updated, bound) => ViewsChanged(bound.Document).Attach(_ => updated))
           from changed in definition.Looks.Traverse(looks =>
               Subscriptions.Changed(looks).Attach(_ => refresh)
               >> SelectionChanged(definition.Binding).Attach(_ =>
                   when(looks.Value.Exists(static look => look.Scope.Selection is not ObjectSelection.Any && !look.Effects.IsEmpty), refresh).As())).As()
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
            Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document)),
            Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document)),
            Subscriptions.On<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document)))
            .Choose(serial => binding.Switch(
                serial,
                everywhere: static (raised, _) => Some(raised),
                bound: static (raised, bound) => Conversions.Present(raised == bound.Document.RuntimeSerialNumber, raised)))
            .Coalesced(static _ => unit, static _ => unit)
            .Signal;

    private static bool Shows(ConduitBinding binding, HashSet<Guid> shown, RhinoViewport viewport)
        => binding.Switch(
            (Shown: shown, Viewport: viewport),
            everywhere: static (_, _) => true,
            bound: static (state, bound) => state.Viewport.ParentView?.Document?.RuntimeSerialNumber == bound.Document.RuntimeSerialNumber
                && state.Shown.Contains(state.Viewport.Id));

    private static DisplayConduit Filtered(DisplayConduit conduit, ConduitDefinition definition) {
        conduit.GeometryFilter = definition.Scope.Geometry;
        conduit.SpaceFilter = definition.Space;
        conduit.SetSelectionFilter(definition.Scope.Selection is ObjectSelection.Selected or ObjectSelection.SelectedIncludingSubobjects,
            checkSubObjects: definition.Scope.Selection is ObjectSelection.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(definition.Scope.Objects);
        return conduit;
    }

    private static IO<Unit> Rebound(ConduitDefinition definition, Seq<DisplayConduit> conduits, Atom<HashSet<Guid>> shown, Ref<Option<Owned<Unit>>> slots)
        => definition.Binding.Switch(
            (Definition: definition, Conduits: conduits, Shown: shown, Slots: slots),
            everywhere: static (state, _) =>
                from hosted in Products.Replace(state.Slots, Hosted(state.Definition, 0u, [], exclusive: false))
                from opened in IO.lift(() => state.Conduits.Iter(static conduit => conduit.Enabled = true))
                select unit,
            bound: static (state, bound) => {
                Action<DisplayConduit, RhinoViewport> bind = bound.Exclusive
                    ? static (conduit, viewport) => conduit.ExclusiveBind(viewport)
                    : static (conduit, viewport) => conduit.Bind(viewport);
                return Products.Replace(state.Slots,
                    from resolved in toSeq(bound.Sets).TraverseM(set => Viewports.Resolve(bound.Document, set)).As().Map(static sets => sets.Flatten())
                    let ports = toSeq(resolved.Map(static row => (row.Viewport.Id, row.Viewport)).DistinctBy(static row => row.Id)).Strict()
                    let ids = ports.Map(static row => row.Id).Strict()
                    from native in unless(ids.IsEmpty, Hosted(state.Definition, bound.Document.RuntimeSerialNumber, ids, bound.Exclusive)).As()
                    from marked in IO.lift(() => state.Shown.Swap(_ => toHashSet(ids)))
                    from rebound in IO.lift(() => state.Conduits.Iter(conduit => {
                        conduit.Enabled = false;
                        conduit.UnbindAll();
                        ports.Iter(row => bind(conduit, row.Viewport));
                        conduit.Enabled = !ids.IsEmpty;
                    }))
                    select unit);
            });

    private static IO<Unit> Hosted(ConduitDefinition definition, uint document, Seq<Guid> ports, bool exclusive)
        => from looks in IO.lift(() => definition.Looks.Map(static held => held.Value).IfNone([]))
           let lists = definition.Channels.Choose(static channel => Optional(channel.Widget))
           let configured = definition.Lighting.IsSome || !definition.Clipping.IsEmpty || definition.Depth.IsSome || !looks.IsEmpty
           let requests = lists.IsEmpty
               ? configured ? Seq((List: (ShownWidget?)null, Configured: true)) : Seq<(ShownWidget? List, bool Configured)>()
               : lists.Map(static (list, index) => (List: (ShownWidget?)list, Configured: index is 0))
           from added in requests.IsEmpty
               ? IO.pure(unit)
               : OperatingSystem.IsMacOS()
                   ? requests.TraverseM(row => Added(row.List, definition, row.Configured, looks, document, ports, exclusive)).As().Map(unit)
                   : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(ConduitDefinition)))
           select unit;

    [SupportedOSPlatform("macos")]
    private static unsafe IO<rasm_rhino_handle> Added(ShownWidget? list, ConduitDefinition settings, bool configured, Seq<ObjectLook> looks, uint document, Seq<Guid> ports, bool exclusive)
        => Native.Acquire((document, ports), (session, attached) => {
            Option<(Seq<Light> Lights, DisplayPipelineAttributes.LightingSchema Scheme)> lighting = configured ? settings.Lighting : None;
            using SimpleArrayGeometryPointer? lights = lighting.Map(static value => new SimpleArrayGeometryPointer(value.Lights)).ValueUnsafe();
            Seq<Plane> clipping = configured ? settings.Clipping : [];
            Option<Interval> depth = configured ? settings.Depth : None;
            Interval range = depth.IfNone(default(Interval));
            Seq<ObjectLook> selected = configured ? looks : [];
            Guid[] ids = [.. selected.SelectMany(static look => look.Scope.Objects)];
            rasm_rhino_look_effect[] effects = [.. selected.SelectMany(static look => look.Effects).Select(Effect)];
            Span<rasm_rhino_object_look> rules = new rasm_rhino_object_look[selected.Count];
            fixed (Guid* viewports = ports.AsSpan(), objects = ids)
            fixed (Plane* cuts = clipping.AsSpan())
            fixed (rasm_rhino_look_effect* entries = effects)
            fixed (rasm_rhino_object_look* rows = rules)
            {
                int firstObject = 0;
                int firstEffect = 0;
                ReadOnlySpan<ObjectLook> configuredLooks = selected.AsSpan();
                for (int index = 0; index < configuredLooks.Length; index++)
                {
                    (ObjectScope scope, Seq<LookEffect> rowEffects) = configuredLooks[index];
                    rules[index] = new() {
                        scope = new() { objects = objects + firstObject, count = (nuint)scope.Objects.Count, geometry = scope.Geometry, selection = (rasm_rhino_selection_scope)scope.Selection },
                        effects = entries + firstEffect,
                        effect_count = (nuint)rowEffects.Count,
                    };
                    firstObject += scope.Objects.Count;
                    firstEffect += rowEffects.Count;
                }

                rasm_rhino_conduit conduit = new() {
                    viewports = viewports, viewport_count = (nuint)ports.Count,
                    looks = rows, look_count = (nuint)rules.Length,
                    clipping = cuts, clipping_count = (nuint)clipping.Count,
                    depth = depth.IsSome ? &range : null,
                    lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
                    lighting = lighting.Map(static value => value.Scheme).IfNone(default(DisplayPipelineAttributes.LightingSchema)),
                    document = document,
                    space = settings.Space,
                    flags = (exclusive && list is not null ? rasm_rhino_conduit_flags.exclusive : default)
                        | (settings.Extents ? rasm_rhino_conduit_flags.extents : default),
                };
                rasm_rhino_status status = Hosts.Add(session, list?.Handle ?? default, rasm_rhino_host_kind.conduit, new() { conduit = conduit }, attached);
                GC.KeepAlive(settings);
                return status;
            }
        });

    private static rasm_rhino_color ColorOf(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };

    private static rasm_rhino_look_effect Effect(LookEffect effect)
        => effect.Switch<rasm_rhino_look_effect>(
            tinted: static held => new() { kind = rasm_rhino_look_kind.tinted, data = new() { tint = ColorOf(held.Color) } },
            faded: static held => new() { kind = rasm_rhino_look_kind.faded, data = new() { fade = new() { toward = ColorOf(held.Toward), amount = held.Amount } } },
            dithered: static held => new() { kind = rasm_rhino_look_kind.dithered, data = new() { dither = held.Amount } },
            hatched: static held => new() { kind = rasm_rhino_look_kind.hatched, data = new() { hatch = new() { strength = held.Strength, width = held.WidthInPixels } } },
            edged: static held => new() { kind = rasm_rhino_look_kind.edged, data = new() { edges = new() { edge = ColorOf(held.Edge), silhouette = ColorOf(held.Silhouette) } } },
            placed: static held => new() { kind = rasm_rhino_look_kind.placed, data = new() { pose = held.Motion } },
            hidden: static _ => new() { kind = rasm_rhino_look_kind.hidden });

    private static IO<Unit> Redrawn(ConduitBinding binding, RedrawPolicy redraw, IO<Unit> change)
        => binding.Documents.Bind(docs => docs.Fold(change, (body, doc) => Commits.WithinRedraw(doc, redraw, body)));
}
