using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetHost {
    public sealed record Overlay : WidgetHost {
        public Option<RhinoDoc> Document { get; init; }
        public Option<Guid> Viewport { get; init; }
        public Option<Guid> Owner { get; init; }
    }

    public sealed record ObjectHost(RhinoDoc Document, string Singular, string Plural) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool MovesWithAssociated { get; init; }
        public Option<ObjectAttributes> Attributes { get; init; }
    }

    public sealed record Phantom(RhinoDoc Document, string Singular, string Plural) : WidgetHost;

    public sealed record Grips : WidgetHost {
        internal Grips(RhinoDoc document, Guid @object) => (Document, Object) = (document, @object);

        public RhinoDoc Document { get; }
        public Guid Object { get; }
    }
}

public sealed record ShownWidget(IO<BoundingBox> Bounds) {
    internal rasm_rhino_handle Handle { get; init; }

    [SupportedOSPlatform("macos")]
    internal unsafe IO<Unit> Draw(DisplayPipeline pipeline)
        => IO.lift(() => Native.Invoke<Unit>(pipeline.Viewport.Id, (session, _) => NativeMethods.rasm_rhino_display_list_draw(session, Handle, (void*)Interop.NativeNonConstPointer(pipeline))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe partial class Hosts {

    // --- [SHOWING]

    [SupportedOSPlatform("macos")]
    public static IO<ShownWidget> Show<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition, WidgetHost host) where T : notnull
        => Hosted(binding, fresh => definition(fresh.State), host, None).Map(static held => held.Widget);

    [SupportedOSPlatform("macos")]
    public static IO<ShownWidget> ShowGrips<T>(
        RhinoDoc doc, Guid owner, WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition, Func<T, IO<RhinoObject>> construct) where T : notnull
        => Hosted(binding, fresh => definition(fresh.State), new WidgetHost.Grips(doc, owner), Some(construct)).Map(static held => held.Widget);

    [SupportedOSPlatform("macos")]
    public static IO<T> Preview<T>(RhinoDoc doc, Point3d seed, Func<Point3d, Widget> preview, Func<Seq<PointHandler>, IO<T>> prompt)
        => (from cursor in atomIO(seed)
            from shown in Hosted(new WidgetBinding<Point3d>(cursor.ValueIO, static _ => IO.pure(unit)) { Changed = Some(Subscriptions.Changed(cursor).Signal) },
                fresh => preview(fresh.State.Value), new WidgetHost.Overlay { Document = Some(doc) }, None, attach: false)
            from step in prompt([
                PointHandler.MouseMove(args => writeIO(cursor, args.Point).Map(static _ => unit)),
                PointHandler.DynamicDraw(args => shown.Widget.Draw(args.Display))])
            select step).Bracket();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Focus(RhinoDoc doc)
        => Native.Call<Unit>(doc.RuntimeSerialNumber, (session, _) => NativeMethods.rasm_rhino_host_focus(session, doc.RuntimeSerialNumber));

    [SupportedOSPlatform("macos")]
    public static IO<T> Edit<T>(RhinoDoc doc, T initial, Func<WidgetState<T>, Widget> definition) where T : notnull
        => (from held in IO.lift(() => Ref(initial))
            from shown in Show(
                new WidgetBinding<T>(IO.lift(() => held.Value), edit => edit.Applied.Traverse(change => IO.lift(() => atomic(() => change(held.Value).Map(next => held.Value = next)))).As().Map(static _ => unit)),
                definition,
                new WidgetHost.Overlay { Document = Some(doc) })
            from dragged in Native.Find<Unit>(doc.RuntimeSerialNumber, (session, _) => NativeMethods.rasm_rhino_input_list_drag(session, shown.Handle, doc.RuntimeSerialNumber))
            from value in dragged.Match(Some: _ => IO.lift(() => held.Value), None: static () => IO.fail<T>(Errors.Cancelled))
            select value).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Hosted<T>(
        WidgetBinding<T> binding,
        Func<Declarations<T>, Widget> declare,
        WidgetHost host,
        Option<Func<T, IO<RhinoObject>>> shell,
        bool attach = true) where T : notnull
        => from owned in Products.Owned(
            from scope in IO.env
            from initial in binding.Read
            from peer in IO.lift(() => new WidgetPeer<T>(binding, declare, host, attach, shell, scope, new WidgetResources(
                Ref(HashMap<DisplayImage.Pixels, Owned<rasm_rhino_handle>>()), Atom(Option<StyleEnvironment>.None))))
            from widget in peer.Added(initial)
            from hosted in peer.Attached
            from changed in binding.Changed.Traverse(signal => signal.Attach(_ => peer.Refreshed)).As()
            from themed in HostTheme.Changed.Attach(_ => peer.Themed)
            from properties in Documents.PropertiesChanged.Attach(_ => peer.Refreshed)
            from recreated in host.Switch(
                peer,
                overlay: static (_, _) => IO.pure(unit),
                objectHost: static (held, objectHost) => Opened(objectHost.Document).Attach(_ => held.Detached),
                phantom: static (held, phantom) => Subscriptions.Merged(Opened(phantom.Document), Scaled(phantom.Document)).Attach(_ => held.Detached),
                grips: static (_, _) => IO.pure(unit))
            select (Peer: peer, Widget: widget))
           select (owned.Value.Widget, owned.Value.Peer.Refreshed);

    private static HostEvent<Unit> Opened(RhinoDoc doc)
        => Subscriptions.On<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocument += h, static h => RhinoDoc.EndOpenDocument -= h)
            .Documents().In(doc.RuntimeSerialNumber).Choose(static opened => Conversions.Present(!opened.Merge && !opened.Reference, unit));

    private static HostEvent<Unit> Scaled(RhinoDoc doc)
        => Subscriptions.On<UnitsChangedWithScalingEventArgs>(static h => RhinoDoc.UnitsChangedWithScaling += h, static h => RhinoDoc.UnitsChangedWithScaling -= h)
            .Documents(static args => args.DocumentSerialNumber).In(doc.RuntimeSerialNumber).Signal;

    // --- [ATTACHING]

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint AttributePointer(CommonObject attributes);

    [SupportedOSPlatform("macos")]
    internal static IO<rasm_rhino_handle> Attach(ShownWidget shown, WidgetHost host)
        => Native.Acquire(host, (session, attached) => {
            fixed (Guid* pinned = (host is WidgetHost.ObjectHost { Associated: var associated } ? associated : []).AsSpan()) {
                (rasm_rhino_host_kind kind, rasm_rhino_host_data data) = host.Switch<nint, (rasm_rhino_host_kind Kind, rasm_rhino_host_data Data)>(
                    (nint)pinned,
                    overlay: static (_, held) => (rasm_rhino_host_kind.overlay, new() {
                        overlay = new() {
                            viewport = held.Viewport.IfNone(Guid.Empty),
                            owner = held.Owner.IfNone(Guid.Empty),
                            document = held.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u),
                        },
                    }),
                    objectHost: static (ids, held) => (rasm_rhino_host_kind.widget, new() {
                        widget = new() {
                            associated = (Guid*)ids,
                            associated_count = (nuint)held.Associated.Count,
                            attributes = (void*)held.Attributes.Map(static attributes => AttributePointer(attributes)).IfNone(nint.Zero),
                            document = held.Document.RuntimeSerialNumber,
                            follows = held.MovesWithAssociated,
                        },
                    }),
                    phantom: static (_, held) => (rasm_rhino_host_kind.phantom, new() { phantom = held.Document.RuntimeSerialNumber }),
                    grips: static (_, held) => (rasm_rhino_host_kind.grips, new() { grips = new() { document = held.Document.RuntimeSerialNumber, id = held.Object } }));
                rasm_rhino_status status = Add(session, shown.Handle, kind, data, attached);
                GC.KeepAlive(host);
                return status;
            }
        });

    [SupportedOSPlatform("macos")]
    internal static rasm_rhino_status Add(rasm_rhino_session* session, rasm_rhino_handle list, rasm_rhino_host_kind kind, rasm_rhino_host_data data, rasm_rhino_handle* attached) {
        rasm_rhino_host host = new() { data = data, kind = kind };
        return NativeMethods.rasm_rhino_host_add(session, list, &host, attached);
    }

    // --- [DECLARATIONS]

    public static Seq<DeclaredProperty<T>> Declare<T>(T state, UnitsAndTolerances tolerances, Func<WidgetState<T>, Widget> definition, Option<Func<T, T, bool>> locks = default) where T : notnull {
        Pool<double> values = new(rasm_rhino_display_pool.values);
        Declarations<T> declarations = new(state, new StateReading(tolerances, held: false, refused: None), locks, values, (_, _) => (uint)values.Rows.Length);
        _ = definition(declarations.State);
        return declarations.Properties;
    }
}
