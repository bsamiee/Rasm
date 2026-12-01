using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Objects;
using Rasm.Rhino.UI.Inputs;
using Rasm.Rhino.UI.Numeric;
using Rasm.Rhino.UI.Rows;
using Rasm.Rhino.UI.Styling;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Declared<T>(string Caption, Measure Measure, T State, Seq<double> Values, Func<T, ReadOnlySpan<double>, Fin<T>> Set) {
    public string Captioned(int component) =>
        Measure.Components.Count is 1 ? Caption : string.Create(CultureInfo.InvariantCulture, $"{Caption} {component + 1}");

    public Fin<T> With(int component, double value) => Set(State, Values.Map((held, at) => at == component ? value : held).ToArray());
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Declarations<T>(T state, UnitsAndTolerances tolerances, bool held, Option<Error> refused, Pool<double> values, Func<Measure, uint> declared) {

    // --- [STATE]

    private readonly List<(string Caption, Measure Measure, int First, Func<T, ReadOnlySpan<double>, Fin<T>> Set)> parameters = [];
    private readonly List<Func<T, EditArgument, IO<T>>> edits = [];

    public bool Reads { get; private set; }

    public int Width => parameters.Sum(static held => held.Measure.Components.Count);

    public Seq<Declared<T>> Parameters =>
        toSeq(parameters).Map(held => new Declared<T>(held.Caption, held.Measure, state, [.. values.Rows.Slice(held.First, held.Measure.Components.Count)], held.Set)).Strict();

    private bool Held() {
        Reads = true;
        return held;
    }

    // --- [DECLARATIONS]

    public WidgetState<T> State => new(state, tolerances, Held, refused, Parameter, Edit);

    public Option<WidgetState<TItem>> Each<TItem>(Func<T, Seq<TItem>> items, Func<T, Seq<TItem>, T> set) =>
        items(state).Head.Map(head => new WidgetState<TItem>(head, tolerances, Held, refused,
            (caption, measure, read, change) => Parameter(
                caption,
                measure,
                (whole, written) => Merged(items(whole), read, written),
                (whole, given) => Spread(items(whole), read, change, given.ToArray()).Map(changed => set(whole, changed))),
            run => Edit((whole, given) => items(whole).TraverseM(item => run(item, given)).As().Map(changed => set(whole, changed)))));

    private uint Parameter(string caption, Measure measure, Action<T, Span<double>> read, Func<T, ReadOnlySpan<double>, Fin<T>> set) {
        uint first = declared(measure);
        read(state, values.Reserve(measure.Components.Count));
        parameters.Add((caption, measure, (int)first, set));
        return first;
    }

    private StateEdit Edit(Func<T, EditArgument, IO<T>> run) {
        edits.Add(run);
        return new StateEdit { Index = (uint)edits.Count - 1u };
    }

    // --- [STEPS]

    public Fin<T> Stepped(double[] moved) =>
        toSeq(parameters).Fold(Fin.Succ(state), (stepped, held) =>
            values.Rows.Slice(held.First, held.Measure.Components.Count).SequenceEqual(moved.AsSpan(held.First, held.Measure.Components.Count))
                ? stepped
                : stepped.Bind(current => held.Set(current, moved.AsSpan(held.First, held.Measure.Components.Count))));

    public IO<T> Ran(uint edit, EditArgument given) =>
        IO.lift(toSeq(edits).At((int)edit).ToFin(Fault.Of(RhinoReason.Outside, edit))).Bind(run => run(state, given));

    // --- [SELECTIONS]

    private static void Merged<TItem>(Seq<TItem> items, Action<TItem, Span<double>> read, Span<double> written) {
        Span<double> other = stackalloc double[written.Length];
        read(items[0], written);
        foreach (TItem item in items.Tail) {
            read(item, other);
            for (int at = 0; at < written.Length; at++)
                written[at] = written[at].Equals(other[at]) ? written[at] : RhinoMath.UnsetValue;
        }
    }

    private static Fin<Seq<TItem>> Spread<TItem>(Seq<TItem> items, Action<TItem, Span<double>> read, Func<TItem, ReadOnlySpan<double>, Fin<TItem>> change, double[] given) =>
        items.Traverse(item => change(item, Own(item, read, given))).As();

    private static double[] Own<TItem>(TItem item, Action<TItem, Span<double>> read, double[] given) {
        double[] own = new double[given.Length];
        read(item, own);
        return [.. own.Select((held, at) => RhinoMath.IsValidDouble(given[at]) ? given[at] : held)];
    }
}

[SupportedOSPlatform("macos27.0")]
internal abstract unsafe class Shown : IDisposable {

    // --- [EVENTS]

    internal abstract IO<RasmRhinoStatus> On(RasmRhinoDisplayEvent raised);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static RasmRhinoStatus Raised(void* context, RasmRhinoDisplayEvent* raised) =>
        Native.Dispatch<Shown>(context, shown => shown.On(*raised));

    protected static double[] ValuesOf(RasmRhinoDisplayEvent raised) =>
        raised.values is null ? [] : new ReadOnlySpan<double>(raised.values, (int)raised.value_count).ToArray();

    protected static string TextOf(RasmRhinoDisplayEvent raised) =>
        raised.text is null ? "" : new string((char*)raised.text, 0, (int)raised.text_count);

    // --- [HOSTS]

    internal static IO<double> Refresh(WidgetHost host) =>
        from views in IO.lift(() => Viewed(host).Bind(static doc => toSeq(doc.Views)))
        from frames in views.TraverseM(Viewports.Frame).As()
        from main in IO.lift(Conversions.Required(NSScreen.MainScreen))
        let rates = frames.Choose(static frame => Optional(Eto.Forms.Screen.FromRectangle(frame)?.ControlObject as NSScreen)).Map(static screen => (double)screen.MaximumFramesPerSecond)
        select 1d / (rates.IsEmpty ? (double)main.MaximumFramesPerSecond : rates.Fold(0d, Math.Max));

    internal static IO<UnitsAndTolerances> Tolerances(WidgetHost host) =>
        IO.lift(() => host.Switch(
                overlay: static held => held.Document.Match(Some: static doc => doc, None: static () => Conversions.Required(RhinoDoc.ActiveDoc)),
                resident: static held => held.Document,
                phantom: static held => held.Document)
            .Map(Space.Model.Read));

    private static Seq<RhinoDoc> Viewed(WidgetHost host) =>
        host.Switch(
            overlay: static held => held.Document.Match(Some: static doc => Seq(doc), None: static () => Conversions.Rows(RhinoDoc.OpenDocuments())),
            resident: static held => Seq(held.Document),
            phantom: static held => Seq(held.Document));

    // --- [LIFECYCLE]

    public abstract void Dispose();
}

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class Shown<T>(
    WidgetBinding<T> binding,
    Func<Declarations<T>, Widget> lower,
    WidgetHost host,
    Func<ShownWidget, IO<RasmRhinoHandle>> attach,
    Option<Func<T, IO<RhinoObject>>> shell,
    EnvIO scope,
    double rate,
    AtomHashMap<DisplayImage.Pixels, RasmRhinoHandle> images) : Shown where T : notnull {

    // --- [STATE]

    private readonly Ref<Option<Owned<RasmRhinoHandle>>> attached = Ref(Option<Owned<RasmRhinoHandle>>.None);
    private DisplayPools accepted = new(images);
    private DisplayPools candidate = new(images);
    private double refresh = rate;
    private Option<Accepted> shown;
    private Option<T> pressed;
    private RasmRhinoHandle handle;
    private IO<Unit> ended = IO.pure(unit);

    private sealed record Accepted(T State, Declarations<T> Declared, Option<Error> Refused);

    internal ShownWidget Widget => new(Native.Call<BoundingBox>(this, (session, bounds) => NativeMethods.rasm_rhino_display_list_bounds_read(session, handle, bounds))) { Handle = handle };

    private IO<Accepted> Current => IO.lift(() => shown.ToFin(Fault.Of(RhinoReason.Missing, binding)));

    // --- [LIFECYCLE]

    internal IO<ShownWidget> Added(T initial) =>
        from fresh in Lowering(initial, held: false, refusal: None).Catch(error => IO.lift(Dispose).Bind(_ => IO.fail<Declarations<T>>(error))).As()
        from list in Native.Register(binding, this, (session, context, list) => Registered(session, context, list, initial, fresh))
        select Widget;

    internal IO<RasmRhinoHandle> Attached => Products.Replace(attached, attach(Widget)).Scoped(scope);

    internal Unit Ending(IO<Unit> release) {
        ended = release;
        return unit;
    }

    public override void Dispose() {
        accepted.Dispose();
        candidate.Dispose();
    }

    private RasmRhinoStatus Registered(RasmRhinoSession* session, void* context, RasmRhinoHandle* list, T initial, Declarations<T> fresh) {
        RasmRhinoStatus status = candidate.Add(session, new RasmRhinoDisplayCallbacks { on = &Raised, released = &Native.Released, context = context }, list);
        if (status is RasmRhinoStatus.Done) {
            handle = *list;
            Swapped(initial, fresh, None);
        }
        return status;
    }

    // --- [EVENTS]

    internal override IO<RasmRhinoStatus> On(RasmRhinoDisplayEvent raised) =>
        raised.kind switch {
            RasmRhinoDisplayEventKind.Moved => Moved(ValuesOf(raised)),
            RasmRhinoDisplayEventKind.Dropped => Dropped(ValuesOf(raised), raised.replacement),
            RasmRhinoDisplayEventKind.Ran => Committed(at => at.Declared.Ran(raised.edit, new EditArgument(TextOf(raised), Conversions.Present(raised.@object.id), raised.point))),
            RasmRhinoDisplayEventKind.Canceled => Canceled,
            RasmRhinoDisplayEventKind.Transformed => Committed(at => IO.lift(binding.Transformed.ToFin(Fault.Of(RhinoReason.Unsupported, binding)).Bind(transform => transform(at.State, raised.xform)))),
            RasmRhinoDisplayEventKind.Removed => ended.Map(static _ => RasmRhinoStatus.Done),
            RasmRhinoDisplayEventKind.Detached => Detached.Map(static _ => RasmRhinoStatus.Done),
        };

    private IO<RasmRhinoStatus> Moved(double[] values) =>
        from at in Current
        from marked in IO.lift(() => pressed |= Some(at.State))
        from answer in at.Declared.Stepped(values).Match(
            Succ: next =>
                from installed in Lowered(next, held: true, refusal: None, _ => Defined)
                from written in installed.Traverse(_ => binding.Edited(new Edit<T>.Changed(Applies: false, next))).As()
                select installed.IsSome ? RasmRhinoStatus.Done : RasmRhinoStatus.Declined,
            Fail: error => Refusing(at, error, held: true))
        select answer;

    private IO<RasmRhinoStatus> Dropped(double[] values, void** replacement) =>
        from at in Current
        let next = at.Declared.Stepped(values).IfFail(at.State)
        from installed in Lowered(next, held: false, refusal: None, _ => Defined)
        from committed in installed.IsSome ? IO.pure(next) : Lowered(at.State, held: false, refusal: None, _ => Defined).Map(_ => at.State)
        from written in shell.Filter(_ => replacement is not null).Match(
            Some: construct => construct(committed).Map(made => {
                *replacement = (void*)Interop.RhinoObjectConstPointer(made);
                return unit;
            }),
            None: () => binding.Edited(new Edit<T>.Changed(Applies: true, committed)))
        from released in IO.lift(() => pressed = None)
        select RasmRhinoStatus.Done;

    private IO<RasmRhinoStatus> Canceled =>
        from restored in pressed.Traverse(state => Lowered(state, held: false, refusal: None, _ => Defined)).As()
        from cancelled in binding.Edited(new Edit<T>.Cancel())
        from released in IO.lift(() => pressed = None)
        select RasmRhinoStatus.Done;

    private IO<RasmRhinoStatus> Committed(Func<Accepted, IO<T>> step) =>
        from at in Current
        from stepped in step(at).Map(static next => Fin.Succ(next)) | @catch(static error => error.IsExpected, static error => IO.pure(Fin.Fail<T>(error)))
        from answer in stepped.Match(
            Succ: next =>
                from installed in Lowered(next, held: false, refusal: None, _ => Defined)
                from written in installed.Traverse(_ => binding.Edited(new Edit<T>.Changed(Applies: true, next))).As()
                select installed.IsSome ? RasmRhinoStatus.Done : RasmRhinoStatus.Declined,
            Fail: error => Refusing(at, error, held: false))
        select answer;

    private IO<RasmRhinoStatus> Refusing(Accepted at, Error error, bool held) =>
        at.Refused == Some(error)
            ? IO.pure(RasmRhinoStatus.Declined)
            : Lowered(at.State, held, refusal: Some(error), _ => Defined).Map(static _ => RasmRhinoStatus.Declined);

    // --- [CHANGES]

    internal IO<Unit> Refreshed =>
        (from next in binding.Read
         from interval in Refresh(host)
         from kept in IO.lift(() => refresh = interval)
         from at in Current
         from installed in Lowered(next, pressed.IsSome, pressed.IsSome ? at.Refused : None, Changed)
         select unit).OnUiThread();

    internal IO<Unit> Detached => Refreshed >> Attached.Map(static _ => unit);

    // --- [LOWERING]

    private IO<Option<Unit>> Lowered(T next, bool held, Option<Error> refusal, Func<Declarations<T>, IO<Option<Unit>>> cross) =>
        from fresh in Lowering(next, held, refusal)
        from installed in cross(fresh)
        from swapped in IO.lift(() => installed.Map(_ => Swapped(next, fresh, refusal)))
        select installed;

    private IO<Declarations<T>> Lowering(T next, bool held, Option<Error> refusal) =>
        (from tolerances in Tolerances(host)
         from presence in binding.Presence
         from fresh in IO.lift(() => {
             candidate.Clear();
             return new Declarations<T>(next, tolerances, held, refusal, candidate.Values, candidate.Declared);
         })
         from widget in IO.lift(() => lower(fresh))
         from lowered in candidate.Lowered(widget, presence, host, Stated(fresh), refresh)
         select fresh).Scoped(scope);

    private RasmRhinoPresenceFlagBits Stated(Declarations<T> fresh) => binding.Follows || fresh.Reads ? RasmRhinoPresenceFlagBits.Follows : default;

    private Unit Swapped(T next, Declarations<T> fresh, Option<Error> refusal) {
        (accepted, candidate) = (candidate, accepted);
        shown = new Accepted(next, fresh, refusal);
        return unit;
    }

    // --- [CROSSING]

    private IO<Option<Unit>> Defined => Native.Find<Unit>(this, (session, _) => candidate.Define(session, handle, accepted));

    private IO<Option<Unit>> Changed(Declarations<T> fresh) =>
        pressed.IsNone && candidate.Shaped(accepted) && !candidate.Same(accepted)
            ? Native.Find<Unit>(this, (session, _) => {
                fixed (double* values = candidate.Values.Rows)
                    return NativeMethods.rasm_rhino_display_list_values_set(session, handle, 0u, values, (nuint)fresh.Width, candidate.Transition);
            })
            : Defined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Hosts {

    // --- [SHOWING]

    [SupportedOSPlatform("macos27.0")]
    public static IO<ShownWidget> Show<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition, WidgetHost host) where T : notnull =>
        Hosted(binding, fresh => definition(fresh.State), host, shown => Attached(shown, host), None).Map(static held => held.Widget);

    [SupportedOSPlatform("macos27.0")]
    public static IO<ShownWidget> Lower<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition, RhinoDoc doc) where T : notnull =>
        Hosted(binding, fresh => definition(fresh.State), new WidgetHost.Overlay { Document = Some(doc) }, static shown => IO.pure(shown.Handle), None).Map(static held => held.Widget);

    [SupportedOSPlatform("macos27.0")]
    public static IO<Unit> Focus(RhinoDoc doc) =>
        Native.Call<Unit>(doc, (session, _) => NativeMethods.rasm_rhino_ui_object_focus(session, doc.RuntimeSerialNumber));

    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Edit<T>(RhinoDoc doc, T initial, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        (from held in atomIO(initial)
         from shown in Show(
             new WidgetBinding<T>(held.ValueIO, edit => edit.Held.Traverse(value => writeIO(held, value)).As().Map(static _ => unit)),
             definition,
             new WidgetHost.Overlay { Document = Some(doc) })
         from dragged in Native.Find<Unit>(shown, (session, _) => NativeMethods.rasm_rhino_display_list_drag(session, shown.Handle, doc.RuntimeSerialNumber))
         from value in dragged.Match(Some: _ => held.ValueIO, None: static () => IO.fail<T>(Errors.Cancelled))
         select value).Bracket();

    [SupportedOSPlatform("macos27.0")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Hosted<T>(
        WidgetBinding<T> binding,
        Func<Declarations<T>, Widget> lower,
        WidgetHost host,
        Func<ShownWidget, IO<RasmRhinoHandle>> attach,
        Option<Func<T, IO<RhinoObject>>> shell) where T : notnull =>
        from owned in Products.Owned(
            from scope in IO.env
            from refresh in Shown.Refresh(host)
            from initial in binding.Read
            from shown in IO.lift(() => new Shown<T>(binding, lower, host, attach, shell, scope, refresh, AtomHashMap<DisplayImage.Pixels, RasmRhinoHandle>()))
            from widget in shown.Added(initial)
            from hosted in shown.Attached
            from changed in binding.Changed.Traverse(signal => signal.Attach(_ => shown.Refreshed)).As()
            from themed in HostTheme.Changed.Attach(_ => shown.Refreshed)
            from properties in Documents.PropertiesChanged.Attach(_ => shown.Refreshed)
            from recreated in host.Switch(
                shown,
                overlay: static (_, _) => IO.pure(unit),
                resident: static (held, resident) => Opened(resident.Document).Attach(_ => held.Detached),
                phantom: static (held, phantom) => Subscriptions.Merged(Opened(phantom.Document), Scaled(phantom.Document)).Attach(_ => held.Detached))
            select (Shown: shown, Widget: widget))
        from ending in IO.lift(() => owned.Value.Shown.Ending(owned.Release))
        select (owned.Value.Widget, owned.Value.Shown.Refreshed);

    private static HostEvent<Unit> Opened(RhinoDoc doc) =>
        Subscriptions.On<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocument += h, static h => RhinoDoc.EndOpenDocument -= h)
            .Documents().In(doc.RuntimeSerialNumber).Choose(static _ => Some(unit));

    private static HostEvent<Unit> Scaled(RhinoDoc doc) =>
        Subscriptions.On<UnitsChangedWithScalingEventArgs>(static h => RhinoDoc.UnitsChangedWithScaling += h, static h => RhinoDoc.UnitsChangedWithScaling -= h)
            .Documents(static args => args.DocumentSerialNumber).In(doc.RuntimeSerialNumber).Choose(static _ => Some(unit));

    // --- [ATTACHING]

    [SupportedOSPlatform("macos27.0")]
    private static IO<RasmRhinoHandle> Attached(ShownWidget shown, WidgetHost host) =>
        host.Switch(
            shown,
            overlay: static (list, held) => Native.Acquire(list, (session, attached) => {
                RasmRhinoOverlay row = new() {
                    viewport = held.Viewport.IfNone(Guid.Empty),
                    owner = held.Owner.IfNone(Guid.Empty),
                    document = held.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u),
                };
                return NativeMethods.rasm_rhino_ui_object_add(session, list.Handle, &row, attached);
            }),
            resident: static (list, held) => Resident(list, held.Document, held.Associated, held.Follows, &NativeMethods.rasm_rhino_widgets_object_add),
            phantom: static (list, held) => Resident(list, held.Document, held.Associated, held.Follows, &NativeMethods.rasm_rhino_widgets_phantom_object_add));

    [SupportedOSPlatform("macos27.0")]
    private static IO<RasmRhinoHandle> Grips(ShownWidget shown, RhinoObject owner) =>
        Native.Acquire(shown, (session, attached) =>
            NativeMethods.rasm_rhino_grips_enable(session, shown.Handle, new RasmRhinoObject { document = owner.Document.RuntimeSerialNumber, id = owner.Id }, attached));

    [SupportedOSPlatform("macos27.0")]
    private static IO<RasmRhinoHandle> Resident(
        ShownWidget shown,
        RhinoDoc document,
        Seq<Guid> associated,
        bool follows,
        delegate*<RasmRhinoSession*, RasmRhinoHandle, RasmRhinoResident*, RasmRhinoHandle*, RasmRhinoStatus> add) =>
        Native.Acquire(shown, (session, attached) => {
            fixed (Guid* ids = associated.ToArray()) {
                RasmRhinoResident row = new() {
                    associated = ids,
                    associated_count = (nuint)associated.Count,
                    document = document.RuntimeSerialNumber,
                    follows = Convert.ToByte(follows),
                };
                return add(session, shown.Handle, &row, attached);
            }
        });

    // --- [FOLLOWING]

    [SupportedOSPlatform("macos27.0")]
    public static IO<Unit> Follow<T>(ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        Documents.Following(doc =>
            from scope in IO.env
            from handles in IO.lift(static () => Ref(HashMap<Guid, Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>()))
            from panel in IO.lift(static () => Ref(Option<Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>.None))
            let synced = Synced(doc, objects, definition, handles, panel).Scoped(scope)
            from post in Mailboxes.Idle<Unit, Unit>(_ => synced)
            from watched in Selections(doc).Attach(_ => post(unit, unit))
            from first in synced
            select unit);

    [SupportedOSPlatform("macos27.0")]
    private static IO<Unit> Synced<T>(
        RhinoDoc doc,
        ObjectDefinition<T> objects,
        Func<WidgetState<T>, Widget> definition,
        Ref<HashMap<Guid, Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>> handles,
        Ref<Option<Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>> panel) where T : notnull =>
        from selected in IO.lift(() => Selected(doc, objects))
        let shown = handles.Value
        from removed in Products.Each(toSeq(shown.Keys).Filter(id => !selected.Exists(held => held.Owner.Id == id)).Map(id => Products.Clear(handles, id)))
        from added in Products.Each(selected.Filter(held => !shown.ContainsKey(held.Owner.Id)).Map(held => Products.Replace(handles, held.Owner.Id, Handled(doc, objects, definition, held.Owner))))
        from paneled in selected.IsEmpty
            ? Products.Clear(panel)
            : panel.Value.Match(Some: static held => held.Value.Refreshed, None: () => Products.Replace(panel, Paneled(doc, objects, definition)).Map(static _ => unit))
        select unit;

    [SupportedOSPlatform("macos27.0")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Handled<T>(RhinoDoc doc, ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition, RhinoObject owner)
        where T : notnull =>
        Hosted(
            new WidgetBinding<T>(
                IO.lift(() => Conversions.Required(doc.Objects.FindId(owner.Id)).Bind(objects.State)),
                edit => edit.Applied.Traverse(state => Written(doc, objects, Seq((owner.Id, state)))).As().Map(static _ => unit)) {
                Changed = Some(Replaced(doc).Choose(id => Conversions.Present(id == owner.Id, unit))),
            },
            fresh => definition(fresh.State) with { Panels = [] },
            new WidgetHost.Overlay { Document = Some(doc) },
            shown => Grips(shown, owner),
            Some<Func<T, IO<RhinoObject>>>(state => objects.Construct(doc, state)));

    [SupportedOSPlatform("macos27.0")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Paneled<T>(RhinoDoc doc, ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        new WidgetHost.Overlay { Document = Some(doc) } switch {
            var host => Hosted(
                new WidgetBinding<Seq<(Guid Id, T State)>>(
                    IO.lift(() => Some(Selected(doc, objects).Map(static held => (held.Owner.Id, held.State))).Filter(static held => !held.IsEmpty).ToFin(Fault.Of(RhinoReason.Missing, objects.Codec.Name))),
                    edit => edit.Applied.Traverse(selection => Written(doc, objects, selection)).As().Map(static _ => unit)) {
                    Changed = Some(Replaced(doc).Choose(static _ => Some(unit))),
                },
                fresh => fresh.Each(
                        static selection => selection.Map(static held => held.State),
                        static (selection, states) => selection.Zip(states).Map(static pair => (pair.Item1.Id, pair.Item2)))
                    .Map(definition)
                    .IfNone(Widget.Empty) with { Parts = [], },
                host,
                shown => Attached(shown, host),
                None),
        };

    private static Seq<(RhinoObject Owner, T State)> Selected<T>(RhinoDoc doc, ObjectDefinition<T> objects) where T : notnull =>
        toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false))
            .Choose(owner => objects.State(owner).ToOption().Map(state => (owner, state)))
            .Strict();

    private static IO<Unit> Written<T>(RhinoDoc doc, ObjectDefinition<T> objects, Seq<(Guid Id, T State)> states) where T : notnull =>
        Commits.Commit(doc, objects.Codec.Name, new RedrawPolicy.AllViews(Deferred: true), states.TraverseM(held =>
                from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(held.Id)))
                from current in IO.lift(objects.State(owner))
                from edited in unless(current.Equals(held.State), objects.Edit(doc, owner, _ => held.State)).As()
                select unit).As())
            .Map(static _ => unit);

    private static HostEvent<Unit> Selections(RhinoDoc doc) =>
        Subscriptions.Merged(
            Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Choose(static _ => Some(unit)),
            Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Choose(static _ => Some(unit)),
            Subscriptions.On<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Choose(static _ => Some(unit)));

    private static HostEvent<Guid> Replaced(RhinoDoc doc) =>
        Subscriptions.Watched<RhinoReplaceObjectEventArgs>(static (watcher, h) => watcher.ReplaceRhinoObject += h)
            .Documents(static args => args.DocumentSerialNumber).In(doc.RuntimeSerialNumber).Choose(static args => Some(args.ObjectId));

    // --- [ROWS]

    public static ControlRows Rows<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        new(scope =>
            from state in binding.Read
            from tolerances in IO.lift(scope.Document.Match(Some: static doc => doc, None: static () => Conversions.Required(RhinoDoc.ActiveDoc)).Map(Space.Model.Read))
            from presence in binding.Presence
            from declared in Declare(state, tolerances, definition)
            select declared
                .Map((parameter, position) => parameter.Measure.Components.Map((component, at) => Field(binding, parameter, component, at, tolerances) with {
                    Enabled = Conversions.Present(!presence.Enabled || presence.Locked.Exists(locked => locked == position), new RowRule(static _ => IO.pure(value: false))),
                }))
                .Bind(static rows => rows)
                .Strict()) {
            Signals = _ => IO.pure(binding.Changed.ToSeq()),
        };

    private static Row Field<T>(WidgetBinding<T> binding, Declared<T> parameter, MeasureComponent component, int at, UnitsAndTolerances units) where T : notnull =>
        component.Format.Switch(
            (Binding: binding, Parameter: parameter, Component: component, At: at, Units: units),
            length: static (held, _) => Row.Of(held.Parameter.Captioned(held.At), Values.Distance(
                Some(Quantities.From(held.Parameter.Values[held.At], held.Units.LengthUnit)),
                Quantities.From(held.Component.Range.Low, held.Units.LengthUnit),
                Quantities.From(held.Component.Range.High, held.Units.LengthUnit),
                modelUnits: true,
                edit => Sent(held.Binding, held.Parameter, held.At, edit.Mapped(length => Quantities.As(length, held.Units.LengthUnit))))),
            angle: static (held, _) => Numbered(held.Binding, held.Parameter, held.Component, held.At),
            number: static (held, _) => Numbered(held.Binding, held.Parameter, held.Component, held.At),
            split: static (held, _) => Numbered(held.Binding, held.Parameter, held.Component, held.At),
            item: static (held, item) => Listed(held.Binding, held.Parameter, item, held.At));

    private static Row Listed<T>(WidgetBinding<T> binding, Declared<T> parameter, ValueFormat.Item item, int at) where T : notnull =>
        parameter.Measure is Measure<bool> && item.Labels.Count is 2
            ? Row.Of(parameter.Captioned(at), Values.Check(Some(parameter.Values[at] is not 0d), edit => Sent(binding, parameter, at, edit.Mapped(static flag => flag ? 1d : 0d))))
            : Row.Of(parameter.Captioned(at), Values.Choice(
                Some((int)Math.Round(parameter.Values[at], MidpointRounding.ToEven)),
                item.Labels.Map(static (label, index) => new ChoiceItem<int>(index, label)),
                edit => Sent(binding, parameter, at, edit.Mapped(static index => (double)index))));

    private static Row Numbered<T>(WidgetBinding<T> binding, Declared<T> parameter, MeasureComponent component, int at) where T : notnull =>
        Displayed(component) switch {
            var (range, shown, held) => Row.Of(parameter.Captioned(at), Values.Number(Some(shown(parameter.Values[at])), range, edit => Sent(binding, parameter, at, edit.Mapped(held)))),
        };

    private static IO<Unit> Sent<T>(WidgetBinding<T> binding, Declared<T> parameter, int at, Edit<double> edit) where T : notnull =>
        edit.Switch(
            (Binding: binding, Parameter: parameter, At: at),
            changed: static (held, changed) => IO.lift(held.Parameter.With(held.At, changed.Value)).Bind(next => held.Binding.Edited(new Edit<T>.Changed(changed.Applies, next))),
            cancel: static (held, _) => held.Binding.Edited(new Edit<T>.Cancel()));

    // --- [PROMPTS]

    private const string Finished = "Press Enter when done";

    public static IO<T> Prompt<T>(RhinoDoc doc, T initial, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        Getters.Stages<T, T>(initial, (state, kit) =>
            from tolerances in IO.lift(() => Space.Model.Read(doc))
            from declared in Declare(state, tolerances, definition)
            from step in Getters.Choice(doc, new GetterRequest<GetOption, StageStep<T, T>>(Finished) {
                Accept = kit.Accept with { Nothing = Some(new NothingEntry<StageStep<T, T>>(None, kit.Done(state))) },
                Options = declared.Bind(parameter => parameter.Measure.Components.Map((component, at) =>
                    OptionSpecs.Of(parameter.Captioned(at), Typed(parameter.Measure, component), parameter.Values[at], value => parameter.With(at, value).Match(Succ: kit.Advance, Fail: kit.Retry)))),
            })
            select step);

    private static OptionType<double> Typed(Measure measure, MeasureComponent component) =>
        component.Format.Switch(
            (Measure: measure, Component: component),
            length: static (held, _) => Ranged(held.Measure, held.Component),
            angle: static (held, _) => Ranged(held.Measure, held.Component),
            number: static (held, _) => Ranged(held.Measure, held.Component),
            split: static (held, _) => Ranged(held.Measure, held.Component),
            item: static (held, item) => Picked(held.Measure, item));

    private static OptionType<double> Picked(Measure measure, ValueFormat.Item item) =>
        measure is Measure<bool> && item.Labels.Count is 2
            ? OptionType.Toggle(new LabelPair(item.Labels[0], item.Labels[1])).Map(static flag => flag ? 1d : 0d, static value => value is not 0d)
            : OptionType.List(toSeq(Enumerable.Range(0, item.Labels.Count)), index => item.Labels[index]).Map(static index => (double)index, static value => (int)Math.Round(value, MidpointRounding.ToEven));

    private static OptionType<double> Ranged(Measure measure, MeasureComponent component) =>
        measure is Measure<int>
            ? OptionType.Integer(Whole(component.Range.Low), Whole(component.Range.High)).Map(static count => (double)count, static value => (int)Math.Round(value, MidpointRounding.ToEven))
            : Displayed(component) switch {
                var (range, shown, held) => OptionType.Number(
                    Conversions.Present(range.Low > double.MinValue, range.Low),
                    Conversions.Present(range.High < double.MaxValue, range.High)).Map(held, shown),
            };

    private static Option<int> Whole(double bound) => Optional(bound).Filter(static held => held is >= int.MinValue and <= int.MaxValue).Map(static held => (int)held);

    // --- [DECLARATIONS]

    public static IO<Seq<Declared<T>>> Declare<T>(T state, UnitsAndTolerances tolerances, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        (from values in use(static () => new Pool<double>())
         let declarations = new Declarations<T>(state, tolerances, held: false, refused: None, values, _ => (uint)values.Rows.Length)
         from widget in IO.lift(() => definition(declarations.State))
         select declarations.Parameters).Bracket();

    private static (NumberRange Range, Func<double, double> Shown, Func<double, double> Held) Displayed(MeasureComponent component) =>
        component.Format.Switch(
            component.Range,
            length: static (range, _) => Scaled(range, 1d, None),
            angle: static (range, held) => held.Display switch {
                DimensionStyle.AngleDisplayFormat.Radians => Scaled(range, 1d, None),
                DimensionStyle.AngleDisplayFormat.Grads => Scaled(range, RhinoMath.ToDegrees(1d) * 10d / 9d, "g"),
                DimensionStyle.AngleDisplayFormat.DecimalDegrees or DimensionStyle.AngleDisplayFormat.DegMinSec => Scaled(range, RhinoMath.ToDegrees(1d), "°"),
            },
            number: static (range, held) => Scaled(range, held.Factor, held.Suffix),
            split: static (range, _) => Scaled(range, 1d, None),
            item: static (range, _) => Scaled(range, 1d, None));

    private static (NumberRange Range, Func<double, double> Shown, Func<double, double> Held) Scaled(NumberRange range, double factor, Option<string> suffix) =>
        (range with {
            Low = Times(range.Low, factor),
            High = Times(range.High, factor),
            Step = range.Step.Map(step => Times(step, factor)),
            Origin = range.Origin.Map(origin => Times(origin, factor)),
            Rest = range.Rest.Map(rest => Times(rest, factor)),
            Suffix = suffix | range.Suffix,
        },
            value => Times(value, factor),
            value => value / factor);

    private static double Times(double value, double factor) => double.Clamp(value * factor, double.MinValue, double.MaxValue);
}
