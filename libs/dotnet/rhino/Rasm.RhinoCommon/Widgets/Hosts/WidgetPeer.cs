using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Editing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal abstract unsafe class WidgetPeer : IDisposable {
    protected sealed record TransferredShell(ObjectTable Table, uint Serial, RhinoObject Object) {
        internal Unit Forget()
            => Optional(Tracked(Table)).Filter(tracked => tracked.TryGetValue(Serial, out RhinoObject? held) && ReferenceEquals(held, Object))
                .Iter(tracked => tracked.Remove(Serial));
    }

    internal abstract IO<rhino_status> On(rhino_display_event raised);
    internal abstract rhino_status Adopted(uint hovered, ulong definition);
    internal abstract rhino_status Patterned(ulong definition, uint part, uint primitive, uint fill, DisplayPipeline pipeline);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static rhino_status Raised(void* context, rhino_display_event* raised) => Native.Dispatch<WidgetPeer>(context,
        peer => raised->kind is rhino_display_event_kind.adopted ? peer.Adopted(raised->held, raised->definition) : Session.Run(peer.On(*raised)));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static rhino_status Paint(void* context, ulong definition, uint part, uint primitive, uint fill, void* pipeline)
        => Native.Dispatch<WidgetPeer>(context, peer => peer.Patterned(definition, part, primitive, fill, BorrowedPipeline((nint)pipeline)));

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern DisplayPipeline BorrowedPipeline(nint pipeline);

    protected static Fin<TransferredShell> Transfer(ObjectTable objects, RhinoObject made, void** replacement)
        => OwnedPointer(made) is not 0 and var native && *replacement is null && made.Document is null
            ? Conversions.Present(made.RuntimeSerialNumber).ToFin(Fault.Of(RhinoReason.Invalid, made.GetType()))
                .Bind(serial => {
                    TransferredShell shell = new(objects, serial, made);
                    return Try.lift(() => Track(objects, serial, made, native)).Run()
                    .Bind(_ => Fault.Unless(Tracked(objects)?.TryGetValue(serial, out RhinoObject? accepted) is true && ReferenceEquals(accepted, made), RhinoReason.Taken, serial))
                    .BiMap(
                        Succ: _ => {
                            ObjectSerial(made) = serial;
                            OwnedPointer(made) = 0;
                            GC.SuppressFinalize(made);
                            *replacement = (void*)native;
                            return shell;
                        },
                        Fail: error => shell.Forget().Return(error));
                })
            : Fault.Of(RhinoReason.Invalid, made.GetType());

    protected static Unit Release(RhinoObject made) => OwnedPointer(made) is not 0 && made.Document is null ? fun(made.Dispose)() : unit;

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref System.Collections.Generic.SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);

    public abstract void Dispose();
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class WidgetPeer<TState>(
    WidgetSource<TState>.State source,
    RhinoDoc document,
    IO<(Widget Widget, WidgetState<TState> State)> defined,
    Atom<Seq<CameraPicture>> pictures,
    Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> readiness,
    IO<Unit> retire,
    Func<IO<Unit>, IO<Unit>> serialize,
    EnvIO scope,
    Store<TState> store,
    Action<Widget, WidgetState<TState>> adopted) : WidgetPeer where TState : notnull {
    private sealed record Definition(DisplayList List, Widget Authored, Seq<CameraPicture> Pictures, HashSet<DisplayImage> Images, bool Keyframed,
        object Request, Action Notify) {
        internal HashMap<Key, Point3d> Targets { get; } = List.Targets;
    }

    private sealed record Sample(BoundComponents Codec, double[] Values);

    private sealed record Capture(ulong Hold, object Request, Option<Key> Mark, Seq<Sample> Samples, Option<StateEdit> Run, Option<ObjectType> Receivers);

    private sealed record GripEdit(uint Document, ObjectRevision Source, Option<TState> State, IO<Unit> Write, Seq<Sample> Samples) {
        internal Option<TransferredShell> Shell { get; set; }
    }

    private readonly Atom<(Option<Definition> Shown, Option<Definition> Pending, rhino_handle Handle, bool Sending)> _mount = Atom(
        (Option<Definition>.None, Option<Definition>.None, default(rhino_handle), false));
    private readonly Atom<Option<StyleEnvironment>> _environment = Atom(Option<StyleEnvironment>.None);

    private readonly Ref<HashMap<ulong, Capture>> _captures = Ref(HashMap<ulong, Capture>());
    private readonly Ref<HashMap<ulong, GripEdit>> _gripEdits = Ref(HashMap<ulong, GripEdit>());
    private readonly Ref<HashMap<DisplayImage, Owned<rhino_handle>>> _images = Ref(HashMap<DisplayImage, Owned<rhino_handle>>());
    private readonly Ref<HashMap<(uint Document, Guid Id, uint Runtime), Owned<rhino_handle>>> _attached = Ref(HashMap<(uint, Guid, uint), Owned<rhino_handle>>());
    private readonly uint _documentSerial = source.Host.Held.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u);
    private readonly DisplayIdentity _identity = new();
    private readonly Paintings _paintings = new();
    private readonly WidgetFocus _focus = new(source.Focus);
    private readonly WidgetFocus _field = new(source.Field);
    private DisplayList? _spare;
    private EditSamples? _edits;
    private object _requested = new();
    private ulong _nativeDefinition;
    private ulong _fieldHold;
    private bool _closing;

    private IO<Definition> Current => IO.lift(() => _mount.Value.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))));

    private IO<DisplayList> Shown => Current.Map(static held => held.List);

    private rhino_handle LiveHandle() => Volatile.Read(ref _closing) ? default : _mount.Value.Handle;

    internal ShownWidget Widget
        => ShownWidget.Of(_documentSerial, LiveHandle) with {
            IsAdopting = () => _mount.Value is ( { IsSome: true } shown, var pending, _, _)
                && (pending.IsSome || shown.Exists(static held => held.Authored.AwaitingSamples)),
            Targets = Current.Map(static held => held.Targets),
            Presented = IO.lift(() => Presentation(_requested)),
            Refreshed = IO.lift(static () => new object()).Bind(request => serialize(RefreshWith(() => request)).Map(_ => Presentation(request))),
            Defined = Current.Map(static held => held.Authored),
            Edits = Some(_edits ??= new EditSamples(Sampled)),
            Pressed = (doc, _, _) => Native.Call<Unit>(typeof(TState), (session, _) => HostNative.rhino_display_list_drag(session, _mount.Value.Handle, doc.RuntimeSerialNumber))
                | @catch(static error => error.Only(RhinoReason.Declined), static _ => unitIO),
        };

    private WidgetPresentation Presentation(object request) => new(viewport => PresentedIn(viewport, request),
        IO.lift(() => _captures.Value.Values.Where(held => ReferenceEquals(held.Request, request)).Select(static held => held.Hold).ToArray()).Bind(active => active.MapM(Interrupted))
            .Map(static outcomes => outcomes.Exists(identity)), () => _captures.Value.Values.Any(held => ReferenceEquals(held.Request, request)));

    private IO<bool> Interrupted(ulong hold) => Native.Call<Unit>(hold, (session, _) => HostNative.rhino_display_list_interrupt(session, _mount.Value.Handle, hold))
        .Map(static _ => true) | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined), static _ => IO.pure(value: false));

    private IO<Option<bool>> PresentedIn(Guid viewport, object request)
        => ShownWidget.Observed(_documentSerial, viewport, LiveHandle).Bind(shown => !ReferenceEquals(_requested, request) ? IO.pure(Option<bool>.None) : shown.Match(
            Some: facts => facts.flags.HasFlag(rhino_display_presentation_flags.attached)
                ? IO.pure(Some(!facts.flags.HasFlag(rhino_display_presentation_flags.staged) && facts.definition == _nativeDefinition
                    && _mount.Value.Shown.Exists(frame => ReferenceEquals(frame.Request, request) && !frame.Authored.AwaitingSamples
                        && CameraPicture.ReadyIn(frame.Pictures, viewport, readiness.Value))))
                : source.Host is WidgetHost.Overlay { Restricted: true } && !_attached.Value.Keys.Any(port => port.Runtime == facts.viewport_serial)
                    ? source.Host.Presentation(viewport, () => ReferenceEquals(_requested, request), static _ => false)
                    : IO.pure(Option<bool>.None),
            None: static () => IO.pure(Option<bool>.None)));

    private IO<Unit> Sampled(EditSamples.Stage stage, Seq<(Key Key, Seq<double> Values)> values)
        => Shown.Bind(list => Native.Call<Unit>(typeof(TState), (session, _) => list.Sampled(session, _mount.Value.Handle, stage, values))).OnMainThread;

    // --- [LIFECYCLE]

    internal static IO<WidgetPeer<TState>> Mount(WidgetSource<TState>.State source, RhinoDoc document, (Widget Widget, WidgetState<TState> State) first,
        IO<(Widget Widget, WidgetState<TState> State)> define, Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> readiness,
        IO<Unit> retire, Store<TState> store, Action<Widget, WidgetState<TState>> adopted)
        => Scopes.Serialized(serialize =>
            from scope in IO.env
            let peer = new WidgetPeer<TState>(source, document, define, pictures, readiness, retire, serialize, scope, store, adopted)
            from shown in peer.Add(first)
            from attached in peer.Attached
            from published in IO.lift(() => adopted(first.Widget, first.State))
            from watched in peer.Watched
            from themed in RhinoTheme.Changed.Within(_ => peer._environment.SwapIO(static _ => None).Map(unit))
            select (peer, peer.Closed));

    internal static (ShownWidget Shown, IO<Unit> Refreshed) Mounted(WidgetPeer<TState> peer) => (peer.Widget, peer.Refreshed);

    private IO<Unit> Closed
        => (IO.lift(() => {
            Volatile.Write(ref _closing, true);
            _ = (_focus.Release(), _field.Release(), Pointed(None), pictures.Swap(static _ => []));
        }) >> _captures.ValueIO.Bind(held => held.Keys.IterM(hold => Interrupted(hold).Map(unit).Ensuring(Canceled(hold).Map(unit))))).OnMainThread;

    private IO<Unit> Add((Widget Widget, WidgetState<TState> State) initial)
        => from first in Lower(initial, _requested)
           from registered in Native.Register(typeof(TState), this, (session, context, list) =>
               first.List.Add(session, new rhino_display_callbacks { @on = &Raised, released = &Native.Released, context = context, paint = &Paint }, list))
               .Ensuring(outcome => when(outcome.IsFail, IO.lift(() => Reclaim(first.List))).As())
           from held in _mount.SwapIO(current => (current.Shown, current.Pending, registered, current.Sending))
           from installed in IO.lift(() => Publish(first, notify: false))
           select unit;

    internal IO<Unit> Refreshed => serialize(RefreshWith(() => _requested));

    private IO<Unit> RefreshWith(Func<object> request)
        => (from token in IO.lift(request)
            from fresh in defined.Bind(held => Lower(held, token))
            from defined in Current.Bind(prior => Native.Call<Unit>(typeof(TState), (session, _) => Define(session, fresh, prior)))
                .Ensuring(outcome => when(outcome.IsFail, IO.lift(() => Reclaim(fresh.List))).As())
            from requested in IO.lift(() => _requested = token)
            from retired in RetiredShapes
            select unit).Ensuring(RetiredImages).OnMainThread;

    private rhino_status Define(rhino_session* session, Definition fresh, Definition shown) {
        Option<Definition> pending = _mount.Value.Pending;
        Definition held = pending.IfNone(shown);
        return (fresh.List.Shaped(held.List), pending) switch {
            (true, { IsNone: true }) => fresh.List.Revalue(session, _mount.Value.Handle, shown.List, !fresh.Keyframed) switch {
                rhino_status.done => Publish(fresh),
                var status => status,
            },
            (true, _) when fresh.List.Values.Span.SequenceEqual(held.List.Values.Span) => ignore(_mount.Swap(current => (current.Shown, Some(fresh), current.Handle, current.Sending)))
                .Return(Recycled(held.List)).Return(rhino_status.done),
            _ => Defined(session, fresh, held.List, pending),
        };
    }

    private rhino_status Defined(rhino_session* session, Definition fresh, DisplayList prior, Option<Definition> replaced) {
        rhino_handle handle = _mount.Swap(current => (current.Shown, Some(fresh), current.Handle, true)).Handle;
        Fin<rhino_status> sent = Try.lift(() => fresh.List.Define(session, handle, prior)).Run();
        bool accepted = sent.Exists(static status => status is rhino_status.done);
        _ = _mount.Swap(current => current.Handle.pool is 0u ? current : (current.Shown,
            accepted || !current.Pending.Exists(frame => ReferenceEquals(frame, fresh)) ? current.Pending : replaced, current.Handle, false));
        return (accepted ? replaced.Iter(held => Recycled(held.List)) : unit).Return(sent.ThrowIfFail());
    }

    internal override rhino_status Adopted(uint hovered, ulong definition) {
        _nativeDefinition = definition;
        return _mount.Value.Pending.Map(adopted => {
            rhino_status published = Publish(adopted, source.Host is WidgetHost.Overlay ? None : Some(hovered));
            return (_mount.Value.Sending ? unit : ignore(RetireAfterCallback.RunSafe())).Return(published);
        }).IfNone(rhino_status.done);
    }

    private rhino_status Publish(Definition fresh, Option<uint> hovered = default, bool notify = true) {
        Option<Definition> prior = _mount.Value.Shown;
        Seq<CameraPicture> exposed = pictures.Value;
        ignore(_mount.Swap(current => (Some(fresh), None, current.Handle, current.Sending)));
        bool CurrentPicture() => !Volatile.Read(ref _closing) && _mount.Value.Shown.Exists(frame => ReferenceEquals(frame, fresh));
        Func<DisplayPipeline, DrawFrameStages, Seq<CameraAperture>, IO<Unit>> apertures = (pipeline, stage, rows)
            => IO.lift(CurrentPicture).Bind(current => current
                ? Native.Call<Unit>(pipeline, (session, _) => PublishedApertures(session, fresh.List, pipeline, stage, rows))
                    | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined), static _ => unitIO)
                : unitIO);

        _ = exposed.IsEmpty && fresh.Pictures.IsEmpty ? unit : ignore(pictures.Swap(_ => fresh.Pictures.Map(picture => picture with {
            Published = apertures,
            Serves = pipeline => CurrentPicture() && ShowsPicture(pipeline),
        }).Strict()));
        ignore(when(!Paintings.SamePictures(exposed, fresh.Pictures), MainLoop.Post(
            IO.lift(() => _mount.Value.Handle.pool is not 0u).Bind(active => when(active, Commits.Drawn(document,
                (exposed + fresh.Pictures).Exists(static picture => picture.Projection is PictureProjection.Standing or PictureProjection.Worn)
                    ? new Redraw.AllViews(Deferred: true)
                    : new Redraw.Overlays(), unitIO)).As()))).As().RunSafe());
        ignore(hovered.Map(part => Pointed(fresh.List.Part(part).Bind(static row => row.HoverKey))));
        _ = _focus.Retain((viewport, key) => Serves(viewport) && fresh.List.Focuses(viewport, key));
        _ = prior.Map(static held => held.List).Map(Recycled).IfNone(unit);
        return (notify ? fun(fresh.Notify)() : unit).Return(rhino_status.done);
    }

    private bool ShowsPicture(DisplayPipeline pipeline)
        => pipeline.Viewport is { Id: var id, ParentView: var view } && (pipeline.IsCapturing
            ? source.Host switch {
                WidgetHost.Overlay { Restricted: true } => _attached.Value.Keys.Any(port => port.Id == id
                    && (view?.Document is not { } owner || port.Document == owner.RuntimeSerialNumber)),
                WidgetHost.Overlay overlay => view is null || overlay.Includes(view),
                WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips or WidgetHost.Drawn
                    => view?.Document?.RuntimeSerialNumber == _documentSerial,
            } : Serves(id, view?.Document?.RuntimeSerialNumber ?? 0u));

    internal override rhino_status Patterned(ulong definition, uint part, uint primitive, uint fill, DisplayPipeline pipeline)
        => !Volatile.Read(ref _closing) && _nativeDefinition == definition
            && _mount.Value.Shown.Bind(frame => frame.List.Pattern(part, primitive))
                .Exists(pattern => FigureDrawing.Shade(Seq(pattern.Mesh), pattern.Material, Some(Native.Argb(new rhino_color { argb = fill })))(pipeline).IsSucc)
            ? rhino_status.done : rhino_status.declined;

    private rhino_status PublishedApertures(rhino_session* session, DisplayList list, DisplayPipeline pipeline, DrawFrameStages stage, Seq<CameraAperture> apertures) {
        Seq<(CameraAperture Area, (uint Part, ulong Identity, uint Primitive) Target)> accepted = apertures.Filter(Paintings.CanEdit)
            .Choose(area => list.Aperture(area).Map(target => (area, target))).Strict();
        rhino_display_aperture[] rows = [.. accepted.Zip(accepted.Scan(0u, static (first, row) => first + (uint)row.Area.Vertices.Count),
            static (row, first) => new rhino_display_aperture {
                part_id = row.Target.Identity, part = row.Target.Part, primitive = row.Target.Primitive,
                vertices = new rhino_range { first = first, count = (uint)row.Area.Vertices.Count },
                flags = (row.Area.Sheet.IsSome ? rhino_display_aperture_flags.world : rhino_display_aperture_flags.none)
                    | (row.Area.Vertices.ForAll(static vertex => vertex.Depth.IsSome) ? rhino_display_aperture_flags.depth : rhino_display_aperture_flags.none),
            })];
        rhino_display_aperture_vertex[] vertices = [.. accepted.Bind(static row => row.Area.Vertices.Map(vertex => new rhino_display_aperture_vertex {
            device = new Vector2d(vertex.Device.X, vertex.Device.Y),
            source = new Vector2d(vertex.Image.X, vertex.Image.Y),
            world = row.Area.Sheet.Map(sheet => sheet.PointAt(vertex.Image)).IfNone(Point3d.Unset),
            depth = vertex.Depth.IfNone(0d),
            reciprocal_w = 1d / vertex.W,
        }))];
        fixed (rhino_display_aperture* rowsAt = rows)
        fixed (rhino_display_aperture_vertex* verticesAt = vertices)
            return HostNative.rhino_display_list_apertures_set(session, _mount.Value.Handle, _nativeDefinition,
                (void*)Rhino.Runtime.Interop.NativeNonConstPointer(pipeline),
                stage == DrawFrameStages.PostDrawObjects ? rhino_pipeline_stage_flags.middleground
                    : stage == DrawFrameStages.DrawForeGround ? rhino_pipeline_stage_flags.foreground : rhino_pipeline_stage_flags.overlays,
                rowsAt, (nuint)rows.Length, verticesAt, (nuint)vertices.Length);
    }

    private Unit Recycled(DisplayList spent) => ignore(Interlocked.CompareExchange(ref _spare, spent.Cleared(), comparand: null));

    private Unit Reclaim(DisplayList spent) {
        (Option<Definition> shown, Option<Definition> pending, _, _) = _mount.Value;
        return shown.Exists(frame => ReferenceEquals(frame.List, spent)) || pending.Exists(frame => ReferenceEquals(frame.List, spent)) ? unit : Recycled(spent);
    }

    private Unit Pointed(Option<Key> key, Guid viewport = default) {
        bool changed = key != source.ObservedHover.Value;
        return key.IsNone && viewport != Guid.Empty && source.HoverView.Value.Exists(observed => observed != viewport)
            ? unit : ignore(key.IsNone || viewport != Guid.Empty || changed
                ? source.HoverView.Swap(_ => key.Bind(_ => Conversions.Present(viewport != Guid.Empty, viewport)))
                : source.HoverView.Value).Return(changed ? ignore(source.ObservedHover.Swap(_ => key)) : unit);
    }

    // --- [LOWERING]

    private IO<Definition> Lower((Widget Widget, WidgetState<TState> State) held, object request)
        => from presence in IO.pure(held.State.Presence)
           from environment in StyleEnvironment.Of(held.State.Theme, _environment.Value)
           from kept in _environment.SwapIO(_ => Some(environment))
           from available in readiness.ValueIO
           from placed in _paintings.Mounted(held.Widget, held.State.Theme, source.Session.Value, available)
           let widget = placed.Widget
           from shadows in environment.Rasters(widget.Styles(presence.StyleSheet), Density(widget))
           let images = toHashSet(widget.Parts.Bind(static part => part.Primitives.Choose(static primitive => primitive switch {
               Primitive.Image { Of: var raster } => Some(raster),
               Primitive.Inset.Pixels { Picture: var raster } => Some<DisplayImage>(raster),
               Primitive.Inset.Model { Annotations: var annotations } => annotations.Map<DisplayImage>(static raster => raster),
               Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Samples or Primitive.Ruler or Primitive.Shape
                   or Primitive.Label or Primitive.Field or Primitive.Burst or Primitive.Inset.Texture or Primitive.Painting or Primitive.Object
                   or Primitive.Grip or CameraPicture => None,
           })) + shadows.Map(static shadow => shadow.Image))
           from handles in toSeq(images).Traverse(image => _images.Value.Find(image)
                   .Match(Some: static owned => IO.pure(owned.Value), None: () => Scopes.Replace(_images, image, image.Added).Scoped(Some(scope)))
                   .Map(handle => (Image: image, Handle: handle)))
               .As()
           let lookup = toHashMap(handles.Map(static row => (row.Image, row.Handle)))
           from shaded in IO.lift(() => environment.Installed(toHashMap(shadows.Map(shadow => (shadow.Key, lookup.Find(shadow.Image).IfNone(default(rhino_handle)))))))
           from list in IO.lift(() => Interlocked.Exchange(ref _spare, value: null) ?? new DisplayList(_identity))
           from lowered in IO.lift(() => list.Lowered(widget, held.Widget, presence, source.Host, Stated(held.State), environment, document, source.Controls.Value,
               image => lookup.Find(image).IfNone(default(rhino_handle))))
               .Ensuring(outcome => when(outcome.IsFail, IO.lift(() => Recycled(list))).As())
           select new Definition(list, held.Widget, placed.Pictures, images, held.State.Transitions.Keyframed, request, () => adopted(held.Widget, held.State));

    private IO<double> Density(Widget widget) {
        HashSet<Guid> ports = toHashSet(widget.Parts.Bind(static part => part.Viewport.ToSeq()));
        bool scoped = !widget.Parts.IsEmpty && widget.Parts.ForAll(static part => part.Viewport.IsSome);
        return (source.Host is WidgetHost.Overlay overlay ? overlay.Documents : IO.pure(Seq(document)))
            .Bind(documents => documents.MapM(doc => (source.Host is WidgetHost.Overlay hosted
                ? WidgetHost.Resolve(hosted, doc)
                : Viewports.Resolve(doc, new ViewScope.Every().Set)).Map(views => views.Filter(row => !scoped || ports.Contains(row.Id))
                .Choose(row => Optional(row.View.DisplayPipeline).Map(static pipeline => (double)pipeline.DpiScale))
                .Filter(static scale => scale is > 0d and < double.PositiveInfinity).Strict()).Bracket()))
            .Map(scales => scales.Flatten().DefaultIfEmpty(1d).Max()).OnMainThread;
    }

    private IO<Unit> RetiredImages
        => from current in _mount.ValueIO
           from retired in _images.Value.Keys.Where(image => !current.Shown.Exists(frame => frame.Images.Contains(image))
                    && !current.Pending.Exists(frame => frame.Images.Contains(image))).IterM(image => Scopes.Clear(_images, image))
           select unit;

    private IO<Unit> RetiredShapes => unless(_mount.ValueIO.Map(current => current.Pending.IsSome || !_captures.Value.IsEmpty || !_gripEdits.Value.IsEmpty), retire).As();

    private IO<Unit> RetireAfterCallback
        => MainLoop.Post(IO.lift(() => Volatile.Read(ref _closing) || _mount.Value.Handle.pool is 0u ? unit
            : ignore(Session.StartAsync(serialize((RetiredImages >> RetiredShapes).OnMainThread), nameof(WidgetPeer)))));

    private rhino_presence_flags Stated(WidgetState<TState> state)
        => (source.Follows || state.Observed ? rhino_presence_flags.follows : rhino_presence_flags.none)
            | (state.Transitions.Keyframed ? rhino_presence_flags.keyframed : rhino_presence_flags.none)
            | rhino_presence_flags.observe;

    // --- [HOSTS]

    private IO<Unit> Attached
        => source.Host switch {
            WidgetHost.Overlay { Restricted: true } overlay => Reconcile(overlay).Scoped(Some(scope)),
            WidgetHost.Overlay or WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips => Attach((_documentSerial, Guid.Empty, 0u)).Scoped(Some(scope)),
            WidgetHost.Drawn => unitIO,
        };

    private IO<Unit> Reconcile(WidgetHost.Overlay overlay)
        => from sites in overlay.Sites
           from resolved in toSeq(sites).MapM(site => ShownWidget.Observed(site.Document, site.Id, LiveHandle)
               .Map(facts => facts.Map(current => (site.Document, site.Id, Runtime: current.viewport_serial))))
           let wanted = toHashSet(resolved.Somes())
           let current = toHashSet(_attached.Value.Keys)
           from added in toSeq(wanted - current).IterM(Attach)
           from removed in toSeq(current - wanted).IterM(id => Scopes.Clear(_attached, id))
           from focused in IO.lift(() => _focus.Retain((viewport, _) => Serves(viewport)))
           from repainted in when(wanted != current, overlay.Documents.Bind(documents => documents.IterM(doc => Commits.Drawn(doc, new Redraw.Overlays(), unitIO)))).As()
           select unit;

    private bool Serves(Guid viewport, uint owner = 0u)
        => ShownWidget.Live(owner is 0u ? _documentSerial : owner, viewport, LiveHandle).RunSafe().IfFail(alternative: false);

    private IO<Unit> Attach((uint Document, Guid Id, uint Runtime) port)
        => Scopes.Replace(_attached, port, Native.Acquire(source.Host, (session, attached) => Hosted(session, port.Document, port.Id, attached))).Map(unit);

    private rhino_status Hosted(rhino_session* session, uint owner, Guid viewport, rhino_handle* attached) {
        rhino_status AddHost(rhino_host host) {
            host.flags = source.Responses.GripsDeleted.IsSome && host.kind is rhino_host_kind.grips or rhino_host_kind.widget or rhino_host_kind.phantom
                ? rhino_host_flags.grips_deletable : rhino_host_flags.none;
            return HostNative.rhino_host_add(session, _mount.Value.Handle, &host, attached);
        }

        return source.Host switch {
            WidgetHost.Overlay overlay => AddHost(new() {
                kind = rhino_host_kind.overlay, data = new() {
                    overlay = new() { viewport = viewport, owner = overlay.Owner.IfNone(Guid.Empty), document = owner }
                }
            }),
            WidgetHost.DocumentObject placed => Native.Archived(placed.Attributes, archived => {
                fixed (Guid* pinned = placed.Associated.AsSpan())
                    return AddHost(new() {
                        kind = rhino_host_kind.widget,
                        data = new() {
                            widget = new() {
                                associated = pinned, associated_count = (nuint)placed.Associated.Count, attributes = archived,
                                document = owner, follows = placed.MovesWithAssociated,
                            },
                        },
                    });
            }).IfFail(rhino_status.invalid),
            WidgetHost.Unselectable => AddHost(new() { kind = rhino_host_kind.phantom, data = new() { phantom = owner } }),
            WidgetHost.Grips grips => AddHost(new() {
                kind = rhino_host_kind.grips,
                data = new() { grips = new() { document = owner, id = grips.Object } }
            }),
            WidgetHost.Drawn => rhino_status.invalid,
        };
    }

    private IO<Unit> Watched
        => source.Host switch {
            WidgetHost.DocumentObject => Opened.Within(_ => Detached, Delivery.Started),
            WidgetHost.Unselectable => (Opened + DocumentEvents.UnitsChanged.In(document).Signal()).Within(_ => Detached, Delivery.Started),
            WidgetHost.Overlay { Restricted: true } overlay => overlay.Changed.Within(_ => serialize(Attached), Delivery.Started),
            WidgetHost.Overlay or WidgetHost.Grips or WidgetHost.Drawn => unitIO,
        };

    private HostEvent<Unit> Opened => DocumentEvents.Opened.In(document).Choose(static opened => Conversions.Present(!opened.Merge && !opened.Reference, unit));

    private IO<Unit> Detached => Refreshed >> Attached;

    // --- [EVENTS]

    private static IO<Unit> Ran(StateEdit edit, Option<ObjectType> receivers, rhino_display_event raised) {
        Point3d point = raised.point;
        Option<Guid> viewport = Conversions.Present(raised.viewport);
        IO<Unit> Invoke(Seq<ObjRef> objects) => edit.Invoke(objects, point, viewport);
        Option<RhinoDoc> pickingDocument = Optional(RhinoDoc.FromRuntimeSerialNumber(raised.@object.document))
            .Filter(static doc => !doc.IsClosing);
        IO<Unit> Drop(Guid id)
            => (from doc in IO.lift(pickingDocument.ToFin(Fault.Of(RhinoReason.Missing, raised.@object.document)))
                from first in use(() => new ObjRef(doc, id, raised.component))
                from ran in
                (from onto in receivers
                 from port in viewport
                 select Viewports.With(doc, new ViewportTarget.Id(port), row =>
                     (from screen in Viewports.Screen(row.Viewport)
                      from client in screen.Project(point)
                      let at = Viewports.ToParent(screen.Port, client)
                      select Picks.Within(row.Viewport,
                          new PickRequest(new PickRegion.At(new System.Drawing.Point(
                              (int)double.Round(at.X, MidpointRounding.ToEven), (int)double.Round(at.Y, MidpointRounding.ToEven)))) {
                              SubObjectSelectionEnabled = true,
                          }, context => Offered(doc, first, onto, context))).IfNone(() => Invoke([first]))))
                    .IfNone(() => Invoke([first]))
                select ran).Bracket();

        IO<Unit> Offered(RhinoDoc doc, ObjRef first, ObjectType onto, Rhino.Input.Custom.PickContext context)
            => Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0)).Bind(hits =>
                Invoke(first.Cons(hits.Filter(hit => hit.Object() is { } target && (target.ObjectType & onto) is not ObjectType.None
                    && (hit.ObjectId != first.ObjectId || !hit.GeometryComponentIndex.Equals(first.GeometryComponentIndex))))));

        return Conversions.Present(raised.@object.id).Match(Some: Drop, None: () => Invoke([]));
    }

    internal override IO<rhino_status> On(rhino_display_event raised)
        => IO.lift(Conversions.Known(raised.kind)).Bind(kind => kind switch {
            rhino_display_event_kind.adopted => IO.lift(() => Adopted(raised.held, raised.definition)),
            rhino_display_event_kind.scrub => Shown.Bind(shown => IO.lift(shown.Scrubbed(raised.held, raised.point, source.Theme.Value))).Map(value => {
                *raised.scrubbed = value;
                return rhino_status.done;
            }),
            rhino_display_event_kind.hovered => Shown.Map(shown => Point(raised)
                .Return(Pointed(shown.Part(raised.held).Bind(static part => part.HoverKey), raised.viewport)).Return(rhino_status.done)),
            rhino_display_event_kind.focused => Shown.Map(shown => shown.Part(raised.held).Bind(static part => part.StableTarget)
                .Filter(_ => Serves(raised.viewport, raised.@object.document)).Match(
                    Some: key => _focus.Claim(raised.viewport, key),
                    None: () => _focus.Retain((viewport, _) => raised.viewport != Guid.Empty && viewport != raised.viewport)).Return(rhino_status.done)),
            rhino_display_event_kind.acquired => Acquired(raised),
            rhino_display_event_kind.field_opened => Shown.Map(list => FieldOpened(list, raised).Return(rhino_status.done)),
            rhino_display_event_kind.field_closed => IO.lift(() => FieldClosed(Hold(raised)).Return(rhino_status.done)),
            rhino_display_event_kind.resolving => Resolved(raised),
            rhino_display_event_kind.moved => Written(raised, EditPhase.Preview),
            rhino_display_event_kind.dropped or rhino_display_event_kind.grips_deleted when raised.grip_replacement is not null
                => Preparing(raised, *raised.grip_replacement),
            rhino_display_event_kind.grip_replacement_finished when raised.grip_replacement is not null
                => Finished(raised.@object, *raised.grip_replacement, Hold(raised)),
            rhino_display_event_kind.grip_replacement_finished or rhino_display_event_kind.grips_deleted => IO.pure(rhino_status.invalid),
            rhino_display_event_kind.dropped => Written(raised, EditPhase.Commit).Ensuring(RetireAfterCallback),
            rhino_display_event_kind.ran => (from shown in Shown
                                             let hold = Hold(raised)
                                             let captured = _captures.Value.Find(hold)
                                             let action = hold is 0ul ? shown.Edit(raised.edit) : captured.Bind(static held => held.Run)
                                             from released in Taken(hold)
                                             from edit in IO.lift(action.ToFin(Fault.Of(RhinoReason.Declined, raised.edit)))
                                             from focused in IO.lift(() => Point(raised))
                                             from ran in Ran(edit, captured.Bind(static held => held.Receivers), raised)
                                             select rhino_status.done).Ensuring(RetireAfterCallback),
            rhino_display_event_kind.canceled => Canceled(Hold(raised)).Ensuring(RetireAfterCallback),
            rhino_display_event_kind.transforming => source.Responses.Transforming.Traverse(send => send(raised.xform)).As().Map(static _ => rhino_status.done),
            rhino_display_event_kind.transformed => source.Responses.Transformed.Match(
                Some: transform => source.Source.Write(new Commit<TState>("Transform", state => transform(state, raised.xform))).Map(static _ => rhino_status.done),
                None: static () => IO.pure(rhino_status.done)),
            rhino_display_event_kind.removed => source.Responses.Removed.Traverse(send => send(raised.@object.id)).As()
                .Ensuring(MainLoop.Post(IO.lift(scope.Dispose)))
                .Map(static _ => rhino_status.done),
            rhino_display_event_kind.detached => source.Responses.Detached.Traverse(send => send(raised.@object.id)).As()
                .Bind(_ => MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(Detached, nameof(Detached))))))
                .Map(static _ => rhino_status.done),
        });

    private IO<rhino_status> Written(rhino_display_event raised, EditPhase phase)
        => from shown in Shown
           from edited in IO.lift(() => Edited(shown, raised))
           let changes = (edited.Changed.Map(static row => row.Sample), edited.Held)
           let target = raised.contact is not null ? shown.Part(raised.contact->part).Bind(static part => part.HoverKey) : None
           from focused in IO.lift(() => Point(raised))
           from result in Written(Hold(raised), target, changes, phase, raised.replacement)
           select result;

    private IO<rhino_status> Acquired(rhino_display_event raised)
        => from frame in Current
           let hold = Hold(raised)
           let part = raised.contact is not null ? frame.List.Part(raised.contact->part) : None
           let mark = part.Bind(static row => row.HoverKey).Map(static key => key with { })
           let action = part.Bind(static row => row.Input switch {
               PartInput.Press press => Some(press.Run),
               PartInput.Carry carry => Some(carry.Drop),
               PartInput.Hold => row.Click,
               PartInput.Choose or PartInput.Passive or PartInput.Enclose => None,
           })
           let receivers = part.Bind(static row => row.Input is PartInput.Carry carry ? Some(carry.Onto) : None)
           from held in _captures.Exchange(active => active.AddOrUpdate(hold, new Capture(hold, frame.Request, mark, [], action, receivers)))
           from holding in when(part.Exists(static row => Holds.Follows(row.Input)), Holds.Began(this, raised.@object.document)).As()
           from focused in IO.lift(() => Point(raised))
           from exposed in source.Captured.SwapIO(_ => mark)
           select rhino_status.done;

    private Unit Point(rhino_display_event raised)
        => raised.contact is not null && raised.contact->sampled.viewport is var viewport && viewport != Guid.Empty
            ? raised.contact->sampled.flags.HasFlag(rhino_display_pointer_flags.device)
                ? ignore(source.Pointer.Swap(_ => Some((viewport, new Point2d(raised.contact->sampled.device.X, raised.contact->sampled.device.Y)))))
                : raised.kind is rhino_display_event_kind.hovered
                    ? ignore(source.Pointer.Swap(held => held.Exists(point => point.Viewport == viewport) ? None : held)) : unit
            : unit;

    private Unit FieldOpened(DisplayList list, rhino_display_event raised)
        => raised.contact is not null && Serves(raised.contact->origin.viewport, raised.@object.document)
            ? list.Field(raised.contact->part, raised.edit).Iter(target => {
                _fieldHold = raised.contact->hold;
                _ = _field.Claim(raised.contact->origin.viewport, target);
            })
            : unit;

    private Unit FieldClosed(ulong hold)
        => hold is not 0ul && Interlocked.CompareExchange(ref _fieldHold, value: 0ul, hold) == hold ? _field.Release() : unit;

    private static ulong Hold(rhino_display_event raised) => raised.contact is null ? 0ul : raised.contact->hold;

    private static uint[] Parts(rhino_display_event raised) => new ReadOnlySpan<uint>(raised.parts, checked((int)raised.part_count)).ToArray();

    private IO<rhino_status> Resolved(rhino_display_event raised)
        => Hold(raised) is not 0ul and var hold && !_captures.Value.ContainsKey(hold) ? IO.pure(rhino_status.declined)
            : raised.resolved is null ? IO.pure(rhino_status.done)
            : from shown in Shown
              from edited in IO.lift(() => Edited(shown, raised))
              from changes in IO.lift(edited.Changed.TraverseM(static row => row.Sample.Codec.Canonical(toSeq(row.Sample.Values))
                  .Map(values => (row.Slots, Values: values))).As())
              select changes.Iter(change => change.Slots.Iter(slot => raised.resolved[slot.Index] = change.Values[slot.Offset])).Return(rhino_status.done);

    private Fin<(Seq<(Sample Sample, Seq<(int Offset, int Index)> Slots)> Changed, Seq<Sample> Held)> Edited(DisplayList list, rhino_display_event raised)
        => Fault.Unless(raised.value_count == raised.part_count, RhinoReason.Mismatched, raised.value_count).Map(_ => {
            Map<uint, int> columns = toMap(Parts(raised).Index().Select(static slot => (slot.Item, slot.Index)));
            Seq<Sample> held = _captures.Value.Find(Hold(raised)).Map(static capture => capture.Samples).IfNone([]);
            HashMap<Key, Sample> captured = toHashMap(held.Map(static sample => (sample.Codec.Bound.Key, sample)));
            Seq<(Sample Sample, Seq<(int Offset, int Index)> Slots)> changed = list.Bounds.Choose(Changed).Strict();
            HashSet<Key> keys = toHashSet(changed.Map(static row => row.Sample.Codec.Bound.Key));
            return (changed, changed.Map(static row => row.Sample) + held.Filter(prior => !keys.Contains(prior.Codec.Bound.Key)));

            Option<(Sample Sample, Seq<(int Offset, int Index)> Slots)> Changed((uint First, BoundComponents Codec) row) {
                Seq<(int Offset, int Index)> slots = toSeq(columns.FindRangePairs(row.First, row.First + (uint)row.Codec.Count - 1u))
                    .Map(slot => ((int)(slot.Key - row.First), slot.Value)).Strict();
                return slots.IsEmpty ? None : Updated();

                Option<(Sample Sample, Seq<(int Offset, int Index)> Slots)> Updated() {
                    Option<Sample> prior = captured.Find(row.Codec.Bound.Key);
                    ReadOnlyMemory<double> before = prior.Map<ReadOnlyMemory<double>>(static sample => sample.Values)
                        .IfNone(() => list.Values.Slice((int)row.First, row.Codec.Count));
                    double[] next = [.. Enumerable.Range(0, before.Length).Select(offset =>
                        columns.Find(row.First + (uint)offset).Match(index => raised.values[index], () => before.Span[offset]))];
                    return Conversions.Present(prior.IsSome || !before.Span.SequenceEqual(next),
                        (new Sample(prior.Map(static sample => sample.Codec).IfNone(row.Codec), next), slots));
                }
            }
        });

    private IO<rhino_status> Written(ulong hold, Option<Key> target, (Seq<Sample> Changed, Seq<Sample> Held) samples, EditPhase phase, void** replacement)
        => hold is not 0ul && !_captures.Value.ContainsKey(hold) ? IO.pure(rhino_status.declined)
            : (phase == EditPhase.Preview
                ? _captures.Exchange(prior => prior.Find(hold).Map(active => prior.AddOrUpdate(hold, active with {
                    Mark = active.Mark == target ? active.Mark : target.Map(static key => key with { }),
                    Samples = samples.Held,
                })).IfNone(prior)).Bind(prior => source.Captured.SwapIO(current =>
                    prior.Find(hold).Exists(active => Shares(current, active.Mark))
                        ? _captures.Value.Find(hold).Bind(static active => active.Mark) : current).Map(unit))
                    >> Writes(samples.Changed, phase)
                : Taken(hold).Map(unit) >> (Writes(samples.Held, phase) >> Replaced(replacement))
                .Ensuring(outcome => outcome.IsFail ? CancelSamples(samples.Held) : unitIO))
            .Map(static _ => rhino_status.done);

    private static bool Shares(Option<Key> left, Option<Key> right)
        => left.Match(Some: key => right.Exists(found => ReferenceEquals(found, key)), None: () => right.IsNone);

    private IO<Unit> Writes(Seq<Sample> samples, EditPhase phase)
        => IO.lift(() => samples.Traverse(row => row.Codec.Written(row.Values, phase)).As())
            .Bind(writes => source.Together(writes.IterM(static write => write)));

    private IO<rhino_status> Canceled(ulong hold)
        => Taken(hold).Bind(CancelSamples).Map(static _ => rhino_status.done);

    private IO<Unit> CancelSamples(Seq<Sample> samples)
        => Writes(samples.Filter(sample => !_captures.Value.Values.Any(active =>
            active.Samples.Exists(live => live.Codec.Bound.Key == sample.Codec.Bound.Key))), EditPhase.Cancel);

    private IO<Seq<Sample>> Taken(ulong hold)
        => _captures.Exchange(held => held.Remove(hold)).Bind(prior => prior.Find(hold).Match(
                Some: active => source.Captured.SwapIO(current => Shares(current, active.Mark)
                    ? Optional(_captures.Value.Values.MaxBy(static held => held.Hold)).Bind(static held => held.Mark) : current)
                    .Bind(_ => when(_captures.Value.IsEmpty, Holds.Ended(this)).As()).Map(_ => active.Samples),
                None: static () => IO.pure(Seq<Sample>())));

    // --- [SHELLS]

    private IO<rhino_status> Preparing(rhino_display_event raised, rhino_grip_replacement receipt)
        => (from allowed in IO.lift(() => Fault.Unless(!Volatile.Read(ref _closing) && !_gripEdits.Value.ContainsKey(receipt.request),
                 RhinoReason.Declined, receipt.request))
            let origin = new ObjectRevision(raised.@object.id, receipt.source_serial)
            let serial = raised.@object.document
            from doc in IO.lift(() => Installed(serial, origin).Bind(owner => Optional(owner.Document)).ToFin(Fault.Of(RhinoReason.Missing, origin)))
            from staged in raised.kind is rhino_display_event_kind.grips_deleted
                ? Shown.Bind(list => IO.lift(() => list.Authored(toSeq(Parts(raised))))).Bind(Deleted)
                : Shown.Bind(list => IO.lift(() => Edited(list, raised))).Bind(edited => Prepared(edited.Held))
            from released in Taken(Hold(raised))
            let request = new GripEdit(serial, origin, staged.Item1, staged.Item2, released)
            from remembered in _gripEdits.Exchange(all => all.Add(receipt.request, request))
            from made in when(raised.replacement is not null, IO.lift(request.State.ToFin(Fault.Of(RhinoReason.Missing, origin)))
                .Bind(state => Replaced(doc, state, raised.replacement)).Map(shell => ignore(request.Shell = Some(shell)))).As()
            select rhino_status.done).OnMainThread;

    private IO<(Option<TState>, IO<Unit>)> Deleted(Seq<uint> parts)
        => IO.lift(source.Responses.GripsDeleted.ToFin(Fault.Of(RhinoReason.Unsupported, parts))).Bind(remove => source.Source.Keyed.Match(
               Some: boundary => boundary.Read.Bind(targets => IO.lift(Single(targets))).Bind(target =>
                   PreparedDeletion(remove, parts, target.Value, change => boundary.Write(new KeyedCommit<TState>("Delete grips",
                       (key, value) => key == target.Identity ? change(value) : value) { Selection = Some(HashSet(target.Identity)) }))),
               None: () => source.Source.Read.Bind(states => IO.lift(Single(states))).Bind(before =>
                   PreparedDeletion(remove, parts, before, change => source.Source.Apply(new Commit<TState>("Delete grips", change))))));

    private static Fin<T> Single<T>(Seq<T> values)
        => values.Take(2).Strict() switch {
            [var only] => only,
            [] => Fault.Of(RhinoReason.Missing, typeof(T)),
            _ => Fault.Of(RhinoReason.Mismatched, typeof(T)),
        };

    private static IO<(Option<TState>, IO<Unit>)> PreparedDeletion(Func<TState, Seq<uint>, Fin<TState>> remove,
        Seq<uint> parts, TState before, Func<Func<TState, Fin<TState>>, IO<Unit>> publish)
        => IO.lift(() => remove(before, parts)).Map(after => (Some(after), publish(current =>
            System.Collections.Generic.EqualityComparer<TState>.Default.Equals(current, before) ? after : Fault.Of(RhinoReason.Mismatched, parts))));

    private IO<(Option<TState>, IO<Unit>)> Prepared(Seq<Sample> samples)
        => IO.lift(() => samples.TraverseM(static row => row.Codec.Prepared(row.Values)).As())
            .Bind(store.Prepare).Map(static prepared => (Some(prepared.Candidate), prepared.Publish));

    private IO<rhino_status> Finished(rhino_object sourceObject, rhino_grip_replacement receipt, ulong hold)
        => (from taken in _gripEdits.Exchange(all => all.Remove(receipt.request))
            from completed in taken.Find(receipt.request).Match(Some: edit => Completed(edit, sourceObject, receipt),
                None: () => hold is 0ul ? unitIO : Canceled(hold).Map(unit))
            select rhino_status.done).Ensuring(RetireAfterCallback).OnMainThread;

    private IO<Unit> Completed(GripEdit edit, rhino_object sourceObject, rhino_grip_replacement receipt)
        => receipt.status is not rhino_status.done
            ? IO.lift(() => edit.Shell.Iter(static shell => shell.Forget()))
                >> CancelSamples(edit.Samples)
            : from matched in IO.lift(Fault.Unless(edit.Document == sourceObject.document && edit.Source.Id == sourceObject.id
                       && edit.Source.RuntimeSerialNumber == receipt.source_serial && edit.Document == receipt.installed.document
                       && edit.Shell.ForAll(shell => shell.Serial == receipt.replacement_serial), RhinoReason.Mismatched, receipt.request))
              from owner in IO.lift(() => Installed(receipt.installed.document, new ObjectRevision(receipt.installed.id, receipt.replacement_serial))
                  .ToFin(Fault.Of(RhinoReason.Missing, receipt.installed.id)))
              from published in source.Responses.GripPublication is GripStatePublication<TState>.Source && Volatile.Read(ref _closing)
                  ? unitIO : source.Responses.GripPublication.Published(new GripInstallation<TState>(edit.Source, owner, edit.State), edit.Write)
              select published;

    private static Option<RhinoObject> Installed(uint document, ObjectRevision revision)
        => from doc in Optional(RhinoDoc.FromRuntimeSerialNumber(document)).Filter(static held => !held.IsClosing)
           from owner in Optional(doc.Objects.FindId(revision.Id))
           where !owner.IsDeleted && owner.RuntimeSerialNumber == revision.RuntimeSerialNumber
           select owner;

    private IO<Unit> Replaced(void** replacement)
        => replacement is null || source.Responses.Replaced.IsNone ? unitIO
            : source.Source.Read.Bind(states => IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))))
                .Bind(state => Replaced(document, state, replacement)).Map(unit);

    private IO<TransferredShell> Replaced(RhinoDoc doc, TState state, void** replacement)
        => (from construct in IO.lift(source.Responses.Replaced.ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TState))))
            from made in Scopes.Acquired(construct(state, Fidelity.Final), static held => IO.lift(() => Release(held)).OnMainThread)
            from moved in IO.lift(() => Transfer(doc.Objects, made, replacement)).OnMainThread
            select moved).Bracket();

    // --- [CLEANUP]

    public override void Dispose() {
        _ = (_focus.Release(), _field.Release());
        (Option<Definition> shown, Option<Definition> pending, _, _) = _mount.Value;
        _ = (_mount.Swap(static _ => default), Interlocked.Exchange(ref _spare, value: null), _environment.Swap(static _ => None),
            pictures.Swap(static _ => []), Pointed(None));
        _ = shown.Iter(static frame => ignore(frame.List.Cleared())).Return(pending.Iter(static frame => ignore(frame.List.Cleared())));
    }
}
